//! Where every word of a page goes, and every control and picture among
//! them, in a column a given number of pixels wide.
//!
//! Done once for a page and a width, not once a frame. The lines are what a
//! view draws from, and scrolling is only which of them are on screen. A word
//! is measured once, where it is placed, and the words of one run that land
//! on one line are one fragment drawn with one call, because the space
//! between them is in the text already.
//!
//! A table set as a grid has columns as wide as its cells need where they fit
//! the column, and its cells' words are set in them as a block's are in the
//! page's. Its cells' lines stand side by side, so lines are kept in the
//! order of their tops, each with how far down the page it or any before it
//! reaches, which is what finding the first line on screen halves over.
//!
//! Pure arithmetic over a page and something that measures, host-tested with
//! a measure of a fixed width a byte.

const std = @import("std");
const text_lib = @import("lib").text;
const page_mod = @import("page.zig");
const Bounded = @import("lib").bounded.Bounded;
const rgb = @import("lib").rgb;

const Page = page_mod.Page;
const Block = page_mod.Block;
const Face = page_mod.Face;
const Text = page_mod.Text;

pub const Error = std.mem.Allocator.Error;

/// How much room a control or a picture takes on a line.
pub const Size = struct { w: i32, h: i32 };

/// The pixels in an em: the size a page's text starts at, which is what a
/// media query measures an em by too.
const EM = 16;

/// A box on the page, from the column's left edge and the page's top.
pub const Area = struct { x: i32, y: i32, w: i32, h: i32 };

/// A table set as a grid: where it is, and its cells' boxes among the
/// layout's.
pub const Table = struct { area: Area, first: u32, count: u32 };

/// The window a page is read in, which is what a length written `vw` or `vh`
/// is a share of.
pub const Viewport = struct { w: i32, h: i32 };

/// One item of a flex container: where it landed, and which of the page's
/// boxes it is. Words of the container's own, which no element of the page
/// holds, are one with no box.
pub const Placed = struct {
    area: Area,
    container: ?u32 = null,
};

/// Where one cell of a grid is, and which of the page's cells it is.
pub const Box = struct { area: Area, cell: u32 };

/// A box's own ground and the lines along its sides, and where they are
/// painted: over the box as far as its padding reaches, and not over the
/// margin around it. The lines are painted inside `area`'s edge, and the
/// ground inside them.
pub const Fill = struct {
    area: Area,
    ground: page_mod.Swatch,
    edges: Edges = .{},
    /// How far the corners are rounded.
    radius: i32 = 0,

    pub const Edge = struct { width: i32 = 0, colour: ?rgb.Colour = null };
    pub const Edges = struct { top: Edge = .{}, right: Edge = .{}, bottom: Edge = .{}, left: Edge = .{} };

    /// Whether any line is drawn.
    pub fn lined(self: Fill) bool {
        return self.edges.top.width > 0 or self.edges.right.width > 0 or self.edges.bottom.width > 0 or self.edges.left.width > 0;
    }
};

/// One thing on a line: words from one run, or a control or a picture.
pub const Frag = struct {
    /// From the column's left edge.
    x: i32,
    width: i32,
    /// The run it belongs to, which says what it is: words, how they look
    /// and where they go, or which control or picture.
    run: u32,
    shape: Shape,

    pub const Shape = union(enum) {
        /// Words, by where they are in the page's text.
        words: Words,
        /// A control or a picture, and how tall it is drawn.
        box: i32,
    };

    pub const Words = struct { start: u32, len: u32 };

    /// Whether the place `at` in the page's text is on this fragment. A box
    /// is the whole of its run.
    fn holds(self: Frag, at: u32) bool {
        return switch (self.shape) {
            .words => |words| at >= words.start and at < words.start + @max(words.len, 1),
            .box => true,
        };
    }
};

/// A place in a page that outlasts its layout: a run, and how far into the
/// page's text, which for a box is nowhere in particular.
pub const Place = struct { run: u32, at: u32 };

/// A place, and the top of the line it begins.
pub const Mark = struct { place: Place, y: i32 };

pub const Line = struct {
    /// From the top of the page.
    y: i32,
    height: i32,
    /// How far below `y` the baseline is, which every fragment on the line
    /// shares whatever its face.
    baseline: i32,
    first: u32,
    count: u32,
    block: u32,
    /// The first line of its block: where a list marker goes, and where a
    /// preformatted band begins.
    leads: bool,
    /// The table cell it is in, among the page's, where it is in one.
    cell: ?u32 = null,
    /// How far down the page this line or any before it reaches.
    reach: i32 = 0,
};

/// The room between and around blocks, from the height of a line of body
/// text, so a page set larger spaces larger with it.
pub const Spacing = struct {
    paragraph: i32,
    above_heading: i32,
    below_heading: i32,
    /// Between the entries of one list, which read as a group.
    item: i32,
    /// How far in each list or quotation steps.
    indent: i32,
    /// Around preformatted text, inside the band it sits on.
    inset: i32,
    /// A rule's height; the line is in the middle of it.
    rule: i32,
    /// Between a table cell's words and its edges.
    cell: i32,
    /// The rule between a table's cells.
    hairline: i32,

    pub fn forLine(height: i32) Spacing {
        return .{
            .paragraph = @divTrunc(height * 2, 3),
            .above_heading = height,
            .below_heading = @divTrunc(height, 3),
            .item = @divTrunc(height, 6),
            .indent = height + 4,
            .inset = @divTrunc(height, 2),
            .rule = height,
            .cell = @divTrunc(height, 4),
            .hairline = @max(@divTrunc(height, 18), 1),
        };
    }
};

pub const Layout = struct {
    lines: std.ArrayList(Line) = .empty,
    frags: std.ArrayList(Frag) = .empty,
    /// The tables set as grids, and where each of their cells is.
    tables: std.ArrayList(Table) = .empty,
    boxes: std.ArrayList(Box) = .empty,
    /// Where each item of the page's flex containers was put.
    placed: std.ArrayList(Placed) = .empty,
    /// The grounds the page's boxes paint, in the order they are painted:
    /// a box before the boxes it holds.
    fills: std.ArrayList(Fill) = .empty,
    /// How tall the whole page is.
    height: i32 = 0,
    /// The column it was laid out for, which is what says it needs doing
    /// again.
    width: i32 = 0,

    pub fn deinit(self: *Layout, gpa: std.mem.Allocator) void {
        self.lines.deinit(gpa);
        self.frags.deinit(gpa);
        self.tables.deinit(gpa);
        self.boxes.deinit(gpa);
        self.placed.deinit(gpa);
        self.fills.deinit(gpa);
        self.* = .{};
    }

    pub fn fragsOf(self: *const Layout, line: Line) []const Frag {
        return self.frags.items[line.first..][0..line.count];
    }

    pub fn boxesOf(self: *const Layout, table: Table) []const Box {
        return self.boxes.items[table.first..][0..table.count];
    }

    /// The first line that it or a line before it reaches below `y`, which is
    /// where drawing a view that starts at `y` begins. Found by halving over
    /// how far down the lines reach, which only grows: a long page has
    /// thousands of lines, and a scroll asks this every pass.
    pub fn lineAt(self: *const Layout, y: i32) usize {
        return std.sort.partitionPoint(Line, self.lines.items, y, reachesAbove);
    }

    fn reachesAbove(y: i32, line: Line) bool {
        return line.reach <= y;
    }

    /// What begins the first line reaching below `y` that has anything on
    /// it: what a view keeps its place by when the page is laid out again
    /// under it.
    pub fn markAt(self: *const Layout, y: i32) ?Mark {
        const lines = self.lines.items;
        var i = self.lineAt(y);
        while (i < lines.len) : (i += 1) {
            const frags = self.fragsOf(lines[i]);
            if (frags.len == 0) continue;
            const at: u32 = switch (frags[0].shape) {
                .words => |words| words.start,
                .box => 0,
            };
            return .{ .place = .{ .run = frags[0].run, .at = at }, .y = lines[i].y };
        }
        return null;
    }

    /// Where the line holding `place` is, from the top of the page.
    pub fn lineOf(self: *const Layout, place: Place) ?i32 {
        for (self.lines.items) |line| {
            for (self.fragsOf(line)) |frag| {
                if (frag.run == place.run and frag.holds(place.at)) return line.y;
            }
        }
        return null;
    }
};

/// Lay `page` out `width` pixels wide.
///
/// `metrics` answers four questions of a face: `width(face, bytes)`,
/// `height(face)`, `ascent(face)`, and `fit(face, bytes, room)`, how many of
/// the bytes fit in that many pixels, at a letter's edge. It answers two more
/// of what is not words: `control(page, control)`, the room a control takes,
/// and `picture(page, index, room)`, the room a picture takes in a column
/// `room` wide.
pub fn build(gpa: std.mem.Allocator, page: *const Page, width: i32, spacing: Spacing, metrics: anytype) Error!Layout {
    // A page laid out for a column alone reads shares of the window as
    // shares of a window as wide as it is tall.
    return buildIn(gpa, page, .{ .w = width, .h = width }, spacing, metrics);
}

/// As `build`, for the window `viewport`: what `vw` and `vh` are shares of,
/// and how wide the column is.
pub fn buildIn(gpa: std.mem.Allocator, page: *const Page, viewport: Viewport, spacing: Spacing, metrics: anytype) Error!Layout {
    var out = Layout{ .width = viewport.w };
    errdefer out.deinit(gpa);

    var p = Placer(@TypeOf(metrics)){ .gpa = gpa, .page = page, .out = &out, .metrics = metrics, .spacing = spacing, .viewport = viewport };
    defer {
        p.waiting.deinit(gpa);
        p.fastened.deinit(gpa);
    }
    try p.whole();

    // A box out of the flow leaves its lines where what follows it goes
    // too, so the lines are put in the order of their tops, which is the
    // order a view reads them in.
    if (p.lifted) std.sort.block(Line, out.lines.items, {}, topAbove);
    // A table's cells' lines stand side by side, and one may reach below the
    // next, so how far down any has reached is carried along.
    var reach: i32 = 0;
    for (out.lines.items) |*line| {
        reach = @max(reach, line.y + line.height);
        line.reach = reach;
    }
    out.height = p.y;
    return out;
}

/// The room above `block`, given what came before it.
/// Whether a box has to be laid as a box rather than folded into the column:
/// one that sets its items side by side, or one with a ground of its own or
/// room outside or inside itself, which the column has no other way to
/// paint or leave. One set inline among words is its words' line's.
fn wantsBox(box: page_mod.Container) bool {
    const style = box.style;
    if (style.display == .flex or style.display == .grid or style.lifted() or style.float != .none) return true;
    // A box the page moves from where the flow puts it is moved as a box.
    if (style.positions()) {
        for ([_]page_mod.Unit{ style.inset.top, style.inset.right, style.inset.bottom, style.inset.left }) |unit| {
            if (unit != .auto) return true;
        }
    }
    if (style.display == .@"inline") return false;
    for ([_]page_mod.Unit{ style.height, style.min_height, style.max_height }) |unit| switch (unit) {
        .px, .em, .rem, .vh => return true,
        .auto, .percent, .vw => {},
    };
    if (box.ground != .none) return true;
    const edges = [_]page_mod.Unit{
        style.margin.top,       style.margin.right,       style.margin.bottom,       style.margin.left,
        style.padding.top,      style.padding.right,      style.padding.bottom,      style.padding.left,
        style.border.top.width, style.border.right.width, style.border.bottom.width, style.border.left.width,
    };
    for (edges) |unit| switch (unit) {
        .auto => {},
        else => return true,
    };
    return false;
}

/// The room a box keeps on its four sides, in pixels.
const Room = struct { top: i32 = 0, right: i32 = 0, bottom: i32 = 0, left: i32 = 0 };

/// What setting a box came to, for a flex box measuring an item: the ground
/// the box painted for itself, among the layout's fills, the margin on its
/// sides and above and below it, which its ground does not cover, and the
/// room past its words on the right, which its width takes in.
const Laid = struct { fill: ?usize = null, margin_x: i32 = 0, margin_y: i32 = 0, right: i32 = 0 };

fn gap(spacing: Spacing, before: Block, block: Block) i32 {
    if (block.kind == .heading) return spacing.above_heading;
    if (before.kind == .heading) return spacing.below_heading;
    if (before.kind == .item and block.kind == .item) return spacing.item;
    return spacing.paragraph;
}

/// A place in a block's text: a run, and a byte of its words.
const Spot = struct { run: u32, at: usize };

fn Placer(comptime Metrics: type) type {
    return struct {
        const Self = @This();

        gpa: std.mem.Allocator,
        page: *const Page,
        out: *Layout,
        metrics: Metrics,
        spacing: Spacing,
        /// The window `vw` and `vh` are shares of, and the column's width.
        viewport: Viewport,

        y: i32 = 0,
        block: u32 = 0,
        leads: bool = false,
        /// The block set last, which is what the room above the next one is
        /// read from. Each flex item's first block follows nothing.
        previous: ?Block = null,
        /// The room already left below what was set last, which the room
        /// the next thing asks for above itself stands on rather than adds
        /// to: a box's margin and the browser's own room between blocks meet
        /// as two margins do, the larger of them the room there is.
        owed: i32 = 0,
        /// Where the box being set starts from the column's edge, and where
        /// it ends. Every block is set between them, stepped in by its depth.
        left: i32 = 0,
        right: i32 = 0,
        /// Which of the page's blocks each of its boxes holds, where the page
        /// kept any and one of them asks for box layout. Empty where none do.
        spans: []Owns = &.{},
        /// What each box's words would take at the least and at the most,
        /// once it has been asked.
        extents: []?Extent = &.{},
        /// Whether any box was set out of the flow.
        lifted: bool = false,
        /// How tall the box about to be set is, where the page names both
        /// the top and the bottom it is positioned from and no height of
        /// its own: what the two leave between them.
        stretched: ?i32 = null,
        /// The boxes out of the flow that are still to set, innermost box
        /// last: each is set once the box it is positioned against has been,
        /// since how far down a share of that box reaches is known only
        /// then.
        waiting: std.ArrayList(Waiting) = .empty,
        /// Those fixed to the window, which the page itself sets.
        fastened: std.ArrayList(Waiting) = .empty,
        /// Which way the block's lines lean.
        alignment: page_mod.Alignment = .start,
        /// The table cell being set, among the page's, while one is.
        cell: ?u32 = null,
        /// Where the block's text starts from the column edge, and how much
        /// of the column it has: what the block was given, and what its
        /// line being filled has of that beside the floated boxes.
        block_x0: i32 = 0,
        block_right: i32 = 0,
        x0: i32 = 0,
        room: i32 = 0,
        /// The floated boxes the words beside them go around, while any do.
        floating: Bounded(Afloat, FLOATS_MAX) = .{},

        /// The line being filled: how far along it the next word goes, its
        /// first fragment, and the tallest face on it so far.
        pen: i32 = 0,
        first: u32 = 0,
        ascent: i32 = 0,
        descent: i32 = 0,
        /// The face of the words placed last, which is how tall a line a
        /// break leaves empty is.
        face: Face = .body,

        fn startLine(self: *Self) void {
            self.pen = 0;
            self.first = @intCast(self.out.frags.items.len);
            self.ascent = 0;
            self.descent = 0;
        }

        fn occupied(self: *const Self) bool {
            return self.out.frags.items.len > self.first;
        }

        fn grow(self: *Self, face: Face) void {
            const ascent = self.metrics.ascent(face);
            self.ascent = @max(self.ascent, ascent);
            self.descent = @max(self.descent, self.metrics.height(face) - ascent);
        }

        /// Lay the whole page out. A page that kept boxes, one of which asks
        /// for box layout, is set box by box; any other page is a column of
        /// blocks, as it has always been.
        fn whole(self: *Self) Error!void {
            self.right = self.viewport.w;
            const boxed = self.cover();
            defer {
                self.gpa.free(self.spans);
                self.gpa.free(self.extents);
                self.spans = &.{};
                self.extents = &.{};
            }
            if (!boxed) return self.blocks(0, self.page.blocks.items.len);
            _ = try self.container(0, 0, @max(self.viewport.w, 0), false);
            // A box fixed to the window is set against the window as the
            // page opens on it, whatever is around it in the page.
            const window = Area{ .x = 0, .y = 0, .w = self.viewport.w, .h = self.viewport.h };
            var at: usize = 0;
            while (at < self.fastened.items.len) : (at += 1) {
                const one = self.fastened.items[at];
                try self.set(one, window);
            }
            self.fastened.clearRetainingCapacity();
        }

        /// Wait to set the box `which`, which the page takes out of the
        /// flow: what follows it goes where it would have gone without it,
        /// and it is set once the box it is positioned against has been.
        fn wait(self: *Self, which: u32, x: i32, room: i32) Error!void {
            const one = Waiting{ .box = which, .x = x, .room = room, .y = self.y };
            const style = self.page.containers.items[which].style;
            try (if (style.position == .fixed) &self.fastened else &self.waiting).append(self.gpa, one);
        }

        /// Set the boxes waiting on `frame`, the box they are positioned
        /// against, now that how tall it is is known. A box that is itself
        /// positioned is what its own waiting boxes are set against, so each
        /// takes its own away as it goes.
        fn settle(self: *Self, from: usize, frame: Area) Error!void {
            var at = from;
            while (at < self.waiting.items.len) : (at += 1) {
                const one = self.waiting.items[at];
                try self.set(one, frame);
            }
            self.waiting.shrinkRetainingCapacity(from);
        }

        /// Set one box against `frame`: as wide as it says, or as what the
        /// two sides it names leave between them, at the side it names, and
        /// then moved down to where the top or the bottom it names puts it.
        /// It is set where the flow had reached, since how tall it is, which
        /// a bottom is measured back from, is known only once it is.
        fn set(self: *Self, one: Waiting, frame: Area) Error!void {
            const style = self.page.containers.items[one.box].style;
            const left = self.resolved(style.inset.left, frame.w);
            const right = self.resolved(style.inset.right, frame.w);
            const top = self.resolved(style.inset.top, frame.h);
            const bottom = self.resolved(style.inset.bottom, frame.h);

            var room = one.room;
            if (self.sized(style.width, style.min_width, style.max_width, frame.w)) |wide| {
                room = wide;
            } else if (left != null and right != null) {
                room = @max(frame.w - left.? - right.?, 0);
            }
            var x = one.x;
            if (left) |edge| {
                x = frame.x + edge;
            } else if (right) |edge| {
                x = frame.x + frame.w - edge - room;
            }

            // A box that names both its top and its bottom and no height of
            // its own is as tall as the two leave between them, as it is as
            // wide as the two sides it names leave.
            if (style.height == .auto and top != null and bottom != null) {
                self.stretched = @max(frame.h - top.? - bottom.?, 0);
            }

            const keep_y = self.y;
            const keep_owed = self.owed;
            const keep_previous = self.previous;
            const keep_left = self.left;
            const keep_right = self.right;
            const before = self.mark();
            self.y = one.y;
            self.owed = 0;
            self.previous = null;
            _ = try self.container(one.box, x, room, false);
            const tall = self.y - one.y;
            self.y = keep_y;
            self.owed = keep_owed;
            self.previous = keep_previous;
            self.left = keep_left;
            self.right = keep_right;
            self.lifted = true;

            const down = if (top) |edge|
                frame.y + edge - one.y
            else if (bottom) |edge|
                frame.y + frame.h - edge - tall - one.y
            else
                0;
            self.move(before, 0, down);
        }

        /// How much of the layout has been written.
        fn mark(self: *const Self) Written {
            return .{
                .lines = self.out.lines.items.len,
                .fills = self.out.fills.items.len,
                .boxes = self.out.boxes.items.len,
                .placed = self.out.placed.items.len,
                .tables = self.out.tables.items.len,
            };
        }

        /// Move everything written since `from` by `across` and `down`.
        fn move(self: *Self, from: Written, across: i32, down: i32) void {
            if (across == 0 and down == 0) return;
            for (self.out.lines.items[from.lines..]) |*line| {
                line.y += down;
                for (self.out.frags.items[line.first..][0..line.count]) |*frag| frag.x += across;
            }
            for (self.out.fills.items[from.fills..]) |*fill| {
                fill.area.x += across;
                fill.area.y += down;
            }
            for (self.out.boxes.items[from.boxes..]) |*cell| {
                cell.area.x += across;
                cell.area.y += down;
            }
            for (self.out.placed.items[from.placed..]) |*one| {
                one.area.x += across;
                one.area.y += down;
            }
            for (self.out.tables.items[from.tables..]) |*grid| {
                grid.area.x += across;
                grid.area.y += down;
            }
        }

        /// The blocks `first` up to `last`, one after another down the page.
        fn blocks(self: *Self, first: usize, last: usize) Error!void {
            for (first..last) |index| try self.layBlock(index);
        }

        /// One of the page's blocks, set between `left` and `right` and
        /// stepped in by its depth, below whatever came before it.
        fn layBlock(self: *Self, index: usize) Error!void {
            const block = self.page.blocks.items[index];
            if (self.previous) |before| self.leave(gap(self.spacing, before, block));
            self.previous = block;
            defer self.owed = 0;

            self.block = @intCast(index);
            self.leads = true;
            self.alignment = block.alignment;
            self.startLine();

            const inset: i32 = if (block.kind == .preformatted) self.spacing.inset else 0;
            self.block_x0 = self.left + @as(i32, block.depth) * self.spacing.indent + inset;
            self.block_right = self.right - inset;
            self.lineRoom();

            switch (block.kind) {
                .rule => {
                    try self.out.lines.append(self.gpa, .{
                        .y = self.y,
                        .height = self.spacing.rule,
                        .baseline = 0,
                        .first = @intCast(self.out.frags.items.len),
                        .count = 0,
                        .block = self.block,
                        .leads = true,
                    });
                    self.y += self.spacing.rule;
                    return;
                },
                .table => |grid| return self.table(grid),
                else => {},
            }

            self.y += inset;
            if (block.kind == .preformatted) {
                try self.verbatim(block);
            } else {
                try self.flow(block.first, block.first + block.count);
            }
            try self.endLine(false);
            self.y += inset;
        }

        /// What the box `index` holds, set in a box `room` wide from `x`: its
        /// own blocks, and the boxes it holds among them, in the order they
        /// come. The room the box keeps outside itself, its margin, is left
        /// around it, the room above standing in for the browser's own room
        /// between blocks where it is the larger, as one margin does for
        /// another; the room it keeps inside itself, its padding, steps its
        /// content in and is what its own ground is painted over. A box set
        /// inline among words keeps no room, its words being on the line
        /// they are on, unless it is an `item` of a flex box.
        fn container(self: *Self, index: u32, x: i32, room: i32, item: bool) Error!Laid {
            const span = self.owns(index);
            if (span.first >= span.end) return .{};
            const keep_left = self.left;
            const keep_right = self.right;
            defer {
                self.left = keep_left;
                self.right = keep_right;
            }

            const kept = self.page.containers.items[index];
            const style = kept.style;
            // The height a positioned box was given is this box's and no
            // box's under it.
            const stretched = self.stretched;
            self.stretched = null;
            // An item of a flex box is a box whatever it says it is.
            const boxed = item or style.display != .@"inline";
            const margin = if (boxed) self.roomOf(style.margin, room) else Room{};
            const padding = if (boxed) self.roomOf(style.padding, room) else Room{};
            const edges = if (boxed) self.edgesOf(style.border, room) else Fill.Edges{};
            const lined = edges.top.width > 0 or edges.right.width > 0 or edges.bottom.width > 0 or edges.left.width > 0;

            if (self.previous) |before| self.leave(gap(self.spacing, before, self.page.blocks.items[span.first]));
            self.leave(margin.top);
            self.previous = null;
            self.owed = 0;

            const box_x = x + margin.left;
            const box_w = @max(room - margin.left - margin.right, 0);
            const box_top = self.y;
            // The box's ground goes in before the boxes it holds, so that
            // theirs are painted over it and not under it; how far down it
            // reaches is known once they are set.
            var laid = Laid{
                .margin_x = margin.left + margin.right,
                .margin_y = margin.top + margin.bottom,
                .right = margin.right + edges.right.width + padding.right,
            };
            if (kept.ground != .none or lined) {
                laid.fill = self.out.fills.items.len;
                try self.out.fills.append(self.gpa, .{
                    .area = .{ .x = box_x, .y = box_top, .w = box_w, .h = 0 },
                    .ground = kept.ground,
                    .edges = edges,
                    .radius = self.resolved(style.radius, room) orelse 0,
                });
            }
            const inner_x = box_x + edges.left.width + padding.left;
            const inner_room = @max(box_w - edges.left.width - edges.right.width - padding.left - padding.right, self.spacing.indent * 2);
            self.left = inner_x;
            self.right = inner_x + inner_room;
            self.y += edges.top.width + padding.top;
            const inner_top = self.y;
            const first_line = self.out.lines.items.len;
            const first_fill = self.out.fills.items.len;
            const first_afloat = self.floating.len;
            // The boxes met under this one that are positioned against it,
            // which it sets once how tall it is is known.
            const first_waiting = self.waiting.items.len;
            const before = self.mark();

            if (style.display == .flex or style.display == .grid) {
                try self.flex(index, inner_x, inner_room);
            } else {
                var at = span.first;
                var kids = self.page.childrenOf(index);
                var kid = kids.next();
                while (at < span.end) {
                    if (kid) |next| {
                        const there = self.owns(next);
                        if (there.end <= at) {
                            kid = kids.next();
                            continue;
                        }
                        if (there.first <= at) {
                            if (self.page.containers.items[next].style.lifted()) {
                                try self.wait(next, inner_x, inner_room);
                                kid = kids.next();
                                at = @max(at, there.end);
                                continue;
                            }
                            if (self.page.containers.items[next].style.float != .none) {
                                // Boxes that float, one after another with
                                // nothing of the box's own between them, are
                                // set as one row that wraps.
                                var floated: std.ArrayList(Item) = .empty;
                                defer floated.deinit(self.gpa);
                                var end = there.first;
                                while (kid) |one| : (kid = kids.next()) {
                                    const floating = self.page.containers.items[one].style;
                                    const owned = self.owns(one);
                                    if (floating.float == .none or owned.first != end) break;
                                    try floated.append(self.gpa, .{ .container = one, .style = floating });
                                    end = owned.end;
                                }
                                try self.floats(floated.items, inner_x, inner_room);
                                at = @max(at, end);
                                continue;
                            }
                            kid = kids.next();
                            _ = try self.container(next, inner_x, inner_room, false);
                            at = @max(at, there.end);
                            continue;
                        }
                    }
                    try self.layBlock(at);
                    at += 1;
                }
            }

            // A box reaches as far down as the floated boxes it holds, which
            // are its own to hold and no box's after it.
            for (self.floating.slice()[first_afloat..]) |afloat| self.y = @max(self.y, afloat.bottom);
            self.floating.truncate(first_afloat);

            // The box is as tall as it says where it says, held between the
            // least and most it says; what its words came to otherwise. Words
            // past a height it says are cut off where it says it clips, and
            // keep the box open where it does not, since a face wider than
            // the page's own takes more lines than the page allowed for.
            const came = self.y - inner_top;
            const said = if (stretched orelse self.upright(style.height)) |given| self.heldTall(given, style.min_height, style.max_height) else self.heldTall(came, style.min_height, style.max_height);
            if (said < came and style.clips) self.clip(first_line, first_fill, inner_top + said);
            self.y = inner_top + if (said < came and !style.clips) came else said;

            self.y += padding.bottom + edges.bottom.width;
            if (laid.fill) |fill| self.out.fills.items[fill].area.h = self.y - box_top;

            // The boxes positioned against this one are set now that it is,
            // against the box its lines are drawn inside. The page itself is
            // what a box under no positioned box is set against.
            if (style.positions() or index == 0) {
                try self.settle(first_waiting, .{
                    .x = box_x + edges.left.width,
                    .y = box_top + edges.top.width,
                    .w = @max(box_w - edges.left.width - edges.right.width, 0),
                    .h = @max(self.y - edges.bottom.width - box_top - edges.top.width, 0),
                });
            }
            // A box the page moves from where the flow put it keeps the room
            // it was given and is drawn where the page moved it to.
            if (style.position == .relative or style.position == .sticky) {
                const across = self.resolved(style.inset.left, room) orelse
                    if (self.resolved(style.inset.right, room)) |edge| -edge else 0;
                const down = self.upright(style.inset.top) orelse
                    if (self.upright(style.inset.bottom)) |edge| -edge else 0;
                self.move(before, across, down);
                if (across != 0 or down != 0) self.lifted = true;
            }

            self.y += margin.bottom;
            self.owed = margin.bottom;
            return laid;
        }

        /// Cut off what a box holds at `bottom`: the lines below it are
        /// emptied, and the grounds inside it stop there.
        fn clip(self: *Self, first_line: usize, first_fill: usize, bottom: i32) void {
            for (self.out.lines.items[first_line..]) |*line| {
                if (line.y + line.height > bottom) {
                    line.count = 0;
                    line.height = 0;
                }
            }
            for (self.out.fills.items[first_fill..]) |*fill| {
                if (fill.area.y + fill.area.h > bottom) fill.area.h = @max(bottom - fill.area.y, 0);
            }
        }

        /// Leave at least `wanted` room below what was set last, counting
        /// the room already left there.
        fn leave(self: *Self, wanted: i32) void {
            const more = @max(wanted - self.owed, 0);
            self.y += more;
            self.owed += more;
        }

        /// The lines a box draws along its sides, each as wide in pixels as
        /// it says, and nought wide where it draws none.
        fn edgesOf(self: *const Self, lines: page_mod.BoxStyle.Lines, base: i32) Fill.Edges {
            return .{
                .top = self.edgeOf(lines.top, base),
                .right = self.edgeOf(lines.right, base),
                .bottom = self.edgeOf(lines.bottom, base),
                .left = self.edgeOf(lines.left, base),
            };
        }

        fn edgeOf(self: *const Self, line: page_mod.BoxStyle.Line, base: i32) Fill.Edge {
            return .{ .width = @max(self.resolved(line.width, base) orelse 0, 0), .colour = line.colour };
        }

        /// The room a box keeps on its sides, resolved to pixels against
        /// `base`: nought for a side the page left unsaid, which keeps none.
        fn roomOf(self: *const Self, edges: page_mod.BoxStyle.Edges, base: i32) Room {
            return .{
                .top = self.resolved(edges.top, base) orelse 0,
                .right = self.resolved(edges.right, base) orelse 0,
                .bottom = self.resolved(edges.bottom, base) orelse 0,
                .left = self.resolved(edges.left, base) orelse 0,
            };
        }

        /// Which of the page's blocks the box `index` holds, where the page
        /// kept it: nothing for a box it did not keep.
        fn owns(self: *const Self, index: u32) Owns {
            if (index >= self.spans.len) return .{};
            return self.spans[index];
        }

        /// The words of the run at `index`, which is known to be words.
        fn textAt(self: *const Self, index: u32) Text {
            return self.page.runs.items[index].text;
        }

        /// Close the line being filled. One with nothing on it is kept only
        /// when a break asked for it, as tall as the words before it.
        fn endLine(self: *Self, keep_empty: bool) Error!void {
            if (self.occupied()) {
                // A line ends where its last word does. The space after that
                // word is in the text, and would only lengthen what a link's
                // underline runs under.
                const last = &self.out.frags.items[self.out.frags.items.len - 1];
                switch (last.shape) {
                    .words => |*words| if (words.len > 0 and self.page.text.items[words.start + words.len - 1] == ' ') {
                        words.len -= 1;
                        last.width -= self.metrics.width(self.textAt(last.run).look.face, " ");
                    },
                    .box => {},
                }
                self.lean();
            } else {
                if (!keep_empty) return;
                self.grow(self.face);
            }

            try self.out.lines.append(self.gpa, .{
                .y = self.y,
                .height = self.ascent + self.descent,
                .baseline = self.ascent,
                .first = self.first,
                .count = @intCast(self.out.frags.items.len - self.first),
                .block = self.block,
                .leads = self.leads,
                .cell = self.cell,
            });
            self.y += self.ascent + self.descent;
            self.leads = false;
            self.startLine();
            if (!self.floating.isEmpty()) self.lineRoom();
        }

        /// Where the line being filled starts and how much room it has: the
        /// block's, less what a floated box beside it takes, and never
        /// narrower than a few letters, since a list nested past the
        /// column's edge still has to put its words somewhere. A line left
        /// less than a quarter of its block's room beside a float goes
        /// below the float instead.
        fn lineRoom(self: *Self) void {
            const least = @max(@divTrunc(self.block_right - self.block_x0, 4), self.spacing.indent * 2);
            while (true) {
                var left = self.block_x0;
                var right = self.block_right;
                var below: ?i32 = null;
                for (self.floating.slice()) |afloat| {
                    if (self.y >= afloat.bottom) continue;
                    if (afloat.side == .left) left = @max(left, afloat.right) else right = @min(right, afloat.left);
                    below = @min(below orelse afloat.bottom, afloat.bottom);
                }
                if (right - left >= least or below == null) {
                    self.x0 = left;
                    self.room = @max(right - left, self.spacing.indent * 2);
                    return;
                }
                self.y = below.?;
            }
        }

        /// Move what is on the line being ended along by the room it leaves,
        /// where its block's lines lean to the middle or to the end.
        fn lean(self: *Self) void {
            const frags = self.out.frags.items[self.first..];
            const last = frags[frags.len - 1];
            const left = self.room - (last.x + last.width - self.x0);
            const by = switch (self.alignment) {
                .start => return,
                .center => @divTrunc(left, 2),
                .end => left,
            };
            if (by <= 0) return;
            for (frags) |*frag| frag.x += by;
        }

        /// Put words on the line, joining the fragment before them where
        /// that is the same run and they follow on.
        fn add(self: *Self, run: u32, face: Face, start: u32, len: u32, width: i32) Error!void {
            self.grow(face);
            self.face = face;
            self.pen += width;
            if (self.occupied()) {
                const last = &self.out.frags.items[self.out.frags.items.len - 1];
                if (last.run == run) {
                    switch (last.shape) {
                        .words => |*words| if (words.start + words.len == start) {
                            words.len += len;
                            last.width += width;
                            return;
                        },
                        .box => {},
                    }
                }
            }
            try self.out.frags.append(self.gpa, .{
                .x = self.x0 + self.pen - width,
                .width = width,
                .run = run,
                .shape = .{ .words = .{ .start = start, .len = len } },
            });
        }

        /// A control or a picture, placed as a word is: on this line if it
        /// fits and on the next if it does not, never wider than the column.
        /// Its bottom sits where the words' descent ends, so a control's own
        /// label lines up near their baseline and a picture stands on the
        /// line. A control too wide is cut to the column; a picture comes
        /// already fitted to it, keeping its shape.
        fn box(self: *Self, index: u32, run: page_mod.Run) Error!void {
            const size = self.sizeOf(run, self.room);
            const width = @min(size.w, self.room);
            if (self.pen > 0 and self.pen + width > self.room) try self.endLine(false);
            const descent = self.metrics.height(.body) - self.metrics.ascent(.body);
            self.ascent = @max(self.ascent, size.h - descent);
            self.descent = @max(self.descent, descent);
            self.pen += width;
            try self.out.frags.append(self.gpa, .{
                .x = self.x0 + self.pen - width,
                .width = width,
                .run = index,
                .shape = .{ .box = size.h },
            });
        }

        /// A preformatted block: its words placed a letter at a time wherever
        /// the line runs out, and its line ends where the page put them.
        fn verbatim(self: *Self, block: Block) Error!void {
            for (self.page.runsOf(block), @as(usize, block.first)..) |run, index| switch (run) {
                .text => |text| try self.cut(@intCast(index), text.look.face, text.start, self.page.textOf(text)),
                .control, .picture => try self.box(@intCast(index), run),
                .line_break => try self.endLine(true),
            };
        }

        /// The words of runs `first` up to `last`, broken onto lines at their
        /// spaces. A word runs on from one run into the next where a link or
        /// a change of face falls inside it, so a line never breaks where two
        /// runs meet unless there is a space there.
        fn flow(self: *Self, first: u32, last: u32) Error!void {
            var here = Spot{ .run = first, .at = 0 };
            while (here.run < last) {
                const run = self.page.runs.items[here.run];
                const text = switch (run) {
                    .text => |text| text,
                    .control, .picture => {
                        try self.box(here.run, run);
                        here = .{ .run = here.run + 1, .at = 0 };
                        continue;
                    },
                    .line_break => {
                        try self.endLine(true);
                        here = .{ .run = here.run + 1, .at = 0 };
                        continue;
                    },
                };
                const words = self.page.textOf(text);
                if (here.at == words.len) {
                    here = .{ .run = here.run + 1, .at = 0 };
                    continue;
                }
                if (words[here.at] == ' ') {
                    // The space goes with the word before it. A line that
                    // ends here hands it back; one at the start of a line
                    // follows nothing and is not placed.
                    if (self.occupied()) {
                        const space = self.metrics.width(text.look.face, " ");
                        try self.add(here.run, text.look.face, text.start + @as(u32, @intCast(here.at)), 1, space);
                    }
                    here.at += 1;
                    continue;
                }
                const end = self.wordEnd(here, last);
                const width = self.widthBetween(here, end);
                if (self.pen > 0 and self.pen + width > self.room) try self.endLine(false);
                try self.place(here, end, width);
                here = end;
            }
        }

        /// Where the word starting at `from` ends: at the next space, or at
        /// the end of a run followed by something that is not words, or by
        /// nothing.
        fn wordEnd(self: *const Self, from: Spot, last: u32) Spot {
            var spot = from;
            while (true) {
                const words = self.page.textOf(self.textAt(spot.run));
                if (std.mem.indexOfScalarPos(u8, words, spot.at, ' ')) |space| return .{ .run = spot.run, .at = space };
                const next = spot.run + 1;
                if (next == last or self.page.runs.items[next] != .text) return .{ .run = spot.run, .at = words.len };
                spot = .{ .run = next, .at = 0 };
            }
        }

        fn widthBetween(self: *const Self, from: Spot, to: Spot) i32 {
            var total: i32 = 0;
            var index = from.run;
            while (index <= to.run) : (index += 1) {
                const piece = self.pieceOf(index, from, to);
                total += self.metrics.width(self.textAt(index).look.face, piece.words);
            }
            return total;
        }

        /// Put the word from `from` to `to` on the line, a piece for each run
        /// it crosses, and cut a letter at a time when it is longer than a
        /// line. `width` is what the whole of it measures.
        fn place(self: *Self, from: Spot, to: Spot, width: i32) Error!void {
            const long = width > self.room;
            var index = from.run;
            while (index <= to.run) : (index += 1) {
                const piece = self.pieceOf(index, from, to);
                if (piece.words.len == 0) continue;
                const face = self.textAt(index).look.face;
                if (long) {
                    try self.cut(index, face, piece.start, piece.words);
                } else {
                    // A word inside one run, which is nearly every word, was
                    // measured whole already.
                    const wide = if (from.run == to.run) width else self.metrics.width(face, piece.words);
                    try self.add(index, face, piece.start, @intCast(piece.words.len), wide);
                }
            }
        }

        const Piece = struct { start: u32, words: []const u8 };

        /// What of run `index`'s words lies between `from` and `to`.
        fn pieceOf(self: *const Self, index: u32, from: Spot, to: Spot) Piece {
            const text = self.textAt(index);
            const words = self.page.textOf(text);
            const begin: usize = if (index == from.run) from.at else 0;
            const end: usize = if (index == to.run) to.at else words.len;
            return .{ .start = text.start + @as(u32, @intCast(begin)), .words = words[begin..end] };
        }

        /// Words placed a letter at a time wherever the line runs out: a word
        /// longer than the line, or preformatted text, whose spaces are not
        /// places to break but part of what it says.
        fn cut(self: *Self, index: u32, face: Face, start: u32, words: []const u8) Error!void {
            var rest = words;
            var at = start;
            while (rest.len > 0) {
                var n = self.metrics.fit(face, rest, self.room - self.pen);
                if (n == 0) {
                    if (self.occupied()) {
                        try self.endLine(false);
                        continue;
                    }
                    // Not even one letter fits an empty line. It goes on
                    // anyway, or nothing ever would.
                    n = text_lib.charWidth(rest, 0);
                }
                try self.add(index, face, at, @intCast(n), self.metrics.width(face, rest[0..n]));
                rest = rest[n..];
                at += @intCast(n);
                if (rest.len > 0) try self.endLine(false);
            }
        }

        /// The room a control or a picture takes, a picture fitted to the
        /// room there is.
        fn sizeOf(self: *const Self, run: page_mod.Run, room: i32) Size {
            return switch (run) {
                .control => |which| self.metrics.control(self.page, self.page.controls.items[which]),
                .picture => |which| self.metrics.picture(self.page, which, room),
                .text, .line_break => unreachable,
            };
        }

        /// What a cell's words need at the least and would take at the most.
        fn extent(self: *const Self, cell: page_mod.Cell) Extent {
            return self.extentOfRuns(self.page.cellRuns(cell), self.room);
        }

        /// What some runs' words need at the least, which is their widest
        /// word or box, and would take at the most, which is their longest
        /// line with nothing but their own line ends to break it; a picture
        /// among them fitted to `room`.
        fn extentOfRuns(self: *const Self, runs: []const page_mod.Run, room: i32) Extent {
            var out: Extent = .{};
            var line: i32 = 0;
            for (runs) |run| switch (run) {
                .text => |text| {
                    const face = text.look.face;
                    const words = self.page.textOf(text);
                    line += self.metrics.width(face, words);
                    var each = std.mem.tokenizeScalar(u8, words, ' ');
                    while (each.next()) |word| out.least = @max(out.least, self.metrics.width(face, word));
                },
                .control, .picture => {
                    const size = self.sizeOf(run, room);
                    // A picture the page lets be narrower than it is asks
                    // for nothing at the least; any other keeps its width.
                    const fluid = switch (run) {
                        .picture => |which| self.page.pictures.items[which].fluid,
                        else => false,
                    };
                    if (!fluid) out.least = @max(out.least, size.w);
                    line += size.w;
                },
                .line_break => {
                    out.most = @max(out.most, line);
                    line = 0;
                },
            };
            out.most = @max(out.most, line);
            return out;
        }

        /// A table set as a grid where what its cells need at the least fits
        /// the room, and its cells one after another where it does not.
        ///
        /// Each column is as wide as its widest cell would be on one line,
        /// where every column fits so; otherwise each has what it needs and a
        /// share of the rest by how much more it would take. A cell's words
        /// are set in its column as a block's are in the page's. A row is as
        /// tall as its tallest cell, and a cell spanning rows stretches the
        /// last of them where it needs more.
        fn table(self: *Self, grid: page_mod.Grid) Error!void {
            const cells = self.page.cellsOf(grid);
            const columns: usize = grid.columns;
            const pad = self.spacing.cell;
            const hairline = self.spacing.hairline;

            // Cells a column wide first, then those across several, which
            // widen their columns only by what the columns lack.
            var least: [page_mod.COLUMNS_MAX]i32 = @splat(0);
            var most: [page_mod.COLUMNS_MAX]i32 = @splat(0);
            for (cells) |cell| {
                const at = spanOf(cell, columns);
                if (at.end - at.start != 1) continue;
                const need = self.extent(cell);
                least[at.start] = @max(least[at.start], need.least);
                most[at.start] = @max(most[at.start], need.most);
            }
            for (cells) |cell| {
                const at = spanOf(cell, columns);
                if (at.end - at.start == 1) continue;
                const need = self.extent(cell);
                const between = @as(i32, @intCast(at.end - at.start - 1)) * (2 * pad + hairline);
                spread(least[at.start..at.end], need.least - between);
                spread(most[at.start..at.end], need.most - between);
            }

            // What the columns' words have once each cell's padding and the
            // rules around and between them are off.
            const room = self.room - @as(i32, @intCast(columns)) * (2 * pad + hairline) - hairline;
            const least_sum = sum(least[0..columns]);
            if (least_sum > room) return self.linear(cells);
            const most_sum = sum(most[0..columns]);

            // Where each column's box starts; the last is where the table's
            // last rule ends.
            var edges: [page_mod.COLUMNS_MAX + 1]i32 = undefined;
            edges[0] = self.x0 + hairline;
            for (0..columns) |c| {
                const width = if (most_sum <= room)
                    most[c]
                else
                    least[c] + @divTrunc((room - least_sum) * (most[c] - least[c]), most_sum - least_sum);
                edges[c + 1] = edges[c] + width + 2 * pad + hairline;
            }

            const rows: usize = grid.rows;
            const tops = try self.gpa.alloc(i32, rows);
            defer self.gpa.free(tops);
            const bottoms = try self.gpa.alloc(i32, rows);
            defer self.gpa.free(bottoms);
            // How far down each row must reach for cells spanning into it.
            const needs = try self.gpa.alloc(i32, rows);
            defer self.gpa.free(needs);
            @memset(needs, 0);

            const top = self.y;
            const first_line = self.out.lines.items.len;
            var y = top + hairline;
            var next: usize = 0;
            for (0..rows) |r| {
                tops[r] = y;
                var bottom = y;
                while (next < cells.len and cells[next].row == r) : (next += 1) {
                    const cell = cells[next];
                    const at = spanOf(cell, columns);
                    const left = edges[at.start] + pad;
                    const width = edges[at.end] - hairline - pad - left;
                    const end = try self.setCell(grid.first + @as(u32, @intCast(next)), cell, left, width, y + pad) + pad;
                    const last = @min(r + cell.down - 1, rows - 1);
                    if (last == r) bottom = @max(bottom, end) else needs[last] = @max(needs[last], end);
                }
                bottoms[r] = @max(bottom, needs[r]);
                y = bottoms[r] + hairline;
            }

            const first_box: u32 = @intCast(self.out.boxes.items.len);
            for (cells, grid.first..) |cell, index| {
                const at = spanOf(cell, columns);
                const last = @min(@as(usize, cell.row) + cell.down - 1, rows - 1);
                try self.out.boxes.append(self.gpa, .{
                    .area = .{
                        .x = edges[at.start],
                        .y = tops[cell.row],
                        .w = edges[at.end] - hairline - edges[at.start],
                        .h = bottoms[last] - tops[cell.row],
                    },
                    .cell = @intCast(index),
                });
            }
            try self.out.tables.append(self.gpa, .{
                .area = .{ .x = self.x0, .y = top, .w = edges[columns] - self.x0, .h = y - top },
                .first = first_box,
                .count = @intCast(cells.len),
            });

            // Lines side by side are kept in the order of their tops.
            std.sort.block(Line, self.out.lines.items[first_line..], {}, topAbove);
            self.y = y;
        }

        /// Set a cell's words `width` wide from `x`, its first line's top at
        /// `top`, and say where they end.
        fn setCell(self: *Self, index: u32, cell: page_mod.Cell, x: i32, width: i32, top: i32) Error!i32 {
            const x0 = self.x0;
            const room = self.room;
            defer {
                self.x0 = x0;
                self.room = room;
                self.cell = null;
            }
            self.x0 = x;
            self.room = @max(width, 1);
            self.alignment = cell.alignment;
            self.cell = index;
            self.y = top;
            self.leads = true;
            self.startLine();
            try self.flow(cell.first, cell.first + cell.count);
            try self.endLine(false);
            return self.y;
        }

        /// A flex or grid container: the boxes it holds, and any words of
        /// its own between them, set in rows. A flex row sets its items
        /// side by side with the room its `gap` says between them; one that
        /// wraps begins another row where they do not fit, and a grid begins
        /// one every so many columns. A column stacks its items. Each row is
        /// as tall as its tallest item, and the items are moved along the
        /// row and across it as `justify-content` and `align-items` say, an
        /// item without a height of its own drawn as tall as its row where
        /// they say to stretch.
        ///
        /// An item is as long as it says, in pixels or as a share of the
        /// room or of the window, held between the least and most it says;
        /// one that says nothing is as long as its words would come to on
        /// one line, and no longer than the room. What a row leaves over
        /// goes to the items that grow, in proportion; what it lacks is
        /// taken from those that shrink, in proportion, though not past
        /// their widest word.
        fn flex(self: *Self, index: u32, x: i32, room: i32) Error!void {
            const style = self.page.containers.items[index].style;
            // The room its items share is what it is given, where it says,
            // and the room there is otherwise, held to the least and most
            // it says.
            const wide = @max(self.sized(style.width, style.min_width, style.max_width, room) orelse self.held(room, style.min_width, style.max_width, room), 0);
            var items = try self.gather(index);
            defer items.deinit(self.gpa);
            try self.layRows(items.items, style, x, wide);
        }

        /// A run of floated boxes, set as one row that wraps: each as wide
        /// as it says or as its words come to, and the row at the right
        /// where every one of them floats right. The words that follow go
        /// beside the boxes, as far down as they reach, and the box that
        /// holds them all reaches at least as far.
        fn floats(self: *Self, items: []Item, x: i32, room: i32) Error!void {
            var style = page_mod.BoxStyle{ .display = .flex, .wrap = true, .items = .start, .justify = .end };
            for (items) |item| {
                if (item.style.float == .left) style.justify = .start;
            }
            const top = self.y;
            const first_placed = self.out.placed.items.len;
            try self.layRows(items, style, x, room);
            for (self.out.placed.items[first_placed..]) |placed| {
                const side = self.page.containers.items[placed.container orelse continue].style.float;
                self.floating.append(.{ .left = placed.area.x, .right = placed.area.x + placed.area.w, .bottom = placed.area.y + placed.area.h, .side = side }) catch return;
            }
            self.y = top;
            self.previous = null;
            self.owed = 0;
        }

        /// Set `items` in rows as the container `style` says, `wide` from
        /// `x`: what a flex or grid container does with what it holds.
        fn layRows(self: *Self, items: []Item, style: page_mod.BoxStyle, x: i32, wide: i32) Error!void {
            const down = style.display == .flex and style.direction == .column;
            if (items.len == 0) return;

            const between = self.resolved(style.gap, wide) orelse 0;
            const top = self.y;
            const keep = self.previous;
            defer self.previous = keep;
            const first_line = self.out.lines.items.len;

            for (items) |*item| try self.measure(item, down, wide);
            // The items in the flow are the rows'; the ones out of it are no
            // items of a row, and are set against the box they are
            // positioned from once how tall that box is is known.
            var flowing: usize = items.len;
            while (flowing > 0 and items[flowing - 1].style.lifted()) flowing -= 1;
            for (items[flowing..]) |*item| try self.wait(item.container.?, x, wide);
            var rows: std.ArrayList(Row) = .empty;
            defer rows.deinit(self.gpa);
            if (down) {
                for (0..flowing) |at| try rows.append(self.gpa, .{ .first = at, .end = at + 1 });
            } else if (style.display == .grid) {
                try self.gridRows(&rows, items[0..flowing], style.columns, wide, between);
            } else {
                try self.flexRows(&rows, items[0..flowing], style.wrap, style.justify, wide, between);
            }

            // Each row's items are set where they go along it, then
            // measured, and moved across it once its tallest is known.
            var y = top;
            for (rows.items, 0..) |row, count| {
                if (count > 0) y += between;
                var across: i32 = 0;
                for (items[row.first..row.end]) |*item| {
                    const how = item.style.self_align orelse style.items;
                    const width = if (down) self.acrossOf(item, how, wide) else item.main.?;
                    item.x = x + (if (down) self.offsetOf(how, wide, width) else item.along);
                    try self.lay(item, y, width);
                    if (down) {
                        if (item.main == null) item.main = self.heldTall(item.tall, item.style.min_height, item.style.max_height);
                        across = @max(across, item.main.?);
                    } else {
                        item.tall = self.heldTall(item.tall, item.style.min_height, item.style.max_height);
                        across = @max(across, item.cross orelse item.tall);
                    }
                }
                for (items[row.first..row.end]) |item| {
                    const how = item.style.self_align orelse style.items;
                    const area: Area = if (down)
                        .{ .x = item.x, .y = y, .w = self.acrossOf(&item, how, wide), .h = item.main.? }
                    else area: {
                        const tall = item.cross orelse if (how == .stretch) across else item.tall;
                        break :area .{ .x = item.x, .y = y + self.offsetOf(how, across, tall), .w = item.main.?, .h = tall };
                    };
                    try self.out.placed.append(self.gpa, .{ .area = area, .container = item.container });
                    self.shift(item, 0, area.y - item.y);
                    // The box's own ground is as wide as the item came out,
                    // less the margin its ground does not cover; and as tall
                    // as its row where the item is stretched to it.
                    if (item.laid.fill) |fill| {
                        self.out.fills.items[fill].area.w = @max(area.w - item.laid.margin_x, 0);
                        if (!down and item.cross == null and how == .stretch) self.out.fills.items[fill].area.h = @max(across - item.laid.margin_y, 0);
                    }
                }
                y += across;
            }

            // The container is as long as its rows come to, or as it says.
            var tall = y - top;
            for ([_]page_mod.Unit{ style.min_height, style.height }) |unit| {
                if (self.upright(unit)) |least| tall = @max(tall, least);
            }
            if (self.upright(style.max_height)) |most| tall = @min(tall, most);
            // A column with room to spare puts its items where it says.
            if (down and tall > y - top) {
                const left = tall - (y - top);
                var along: i32 = switch (style.justify) {
                    .start, .between => 0,
                    .center => @divTrunc(left, 2),
                    .end => left,
                };
                const extra: i32 = if (style.justify == .between and flowing > 1) @divTrunc(left, @as(i32, @intCast(flowing - 1))) else 0;
                for (items[0..flowing], self.out.placed.items[self.out.placed.items.len - flowing ..]) |item, *placed| {
                    placed.area.y += along;
                    self.shift(item, 0, along);
                    along += extra;
                }
            }
            self.y = top + tall;
            self.owed = 0;
            // Lines side by side are kept in the order of their tops.
            std.sort.block(Line, self.out.lines.items[first_line..], {}, topAbove);
        }

        /// Set one item's words in a box `width` wide at its `x`, from `y`,
        /// and measure how tall they came to: as tall as they reach, or as
        /// the room its box keeps below them reaches.
        fn lay(self: *Self, item: *Item, y: i32, width: i32) Error!void {
            self.y = y;
            item.y = y;
            item.first = self.out.lines.items.len;
            item.fills_first = self.out.fills.items.len;
            self.previous = null;
            self.owed = 0;
            item.laid = try self.setItem(item, item.x, @max(width, 1));
            item.lines = self.out.lines.items.len - item.first;
            item.fills = self.out.fills.items.len - item.fills_first;
            item.tall = @max(item.tall, self.y - item.y);
            for (self.out.lines.items[item.first..][0..item.lines]) |line| {
                item.tall = @max(item.tall, line.y + line.height - item.y);
            }
        }

        /// How wide an item of a column is: as wide as it says, or as the
        /// column where it is stretched to it, or as its words would come to.
        fn acrossOf(self: *const Self, item: *const Item, how: page_mod.BoxStyle.Items, wide: i32) i32 {
            _ = self;
            return item.cross orelse if (how == .stretch) wide else @min(item.most, wide);
        }

        /// How far across its row an item of `size` moves, where the row is
        /// `across` and the item goes where `how` says.
        fn offsetOf(_: *const Self, how: page_mod.BoxStyle.Items, across: i32, size: i32) i32 {
            return switch (how) {
                .start, .stretch => 0,
                .center => @max(@divTrunc(across - size, 2), 0),
                .end => @max(across - size, 0),
            };
        }

        /// What an item asks for along the axis and across it, where it
        /// says; and, along a row, what its words would come to where it
        /// does not, which is what it starts from.
        fn measure(self: *Self, item: *Item, down: bool, wide: i32) Error!void {
            const style = item.style;
            item.grow = style.grow;
            item.shrink = style.shrink;
            const main_unit = if (style.basis != .auto) style.basis else if (down) style.height else style.width;
            const least_unit = if (down) style.min_height else style.min_width;
            const most_unit = if (down) style.max_height else style.max_width;
            item.cross = if (down)
                self.sized(style.width, style.min_width, style.max_width, wide)
            else
                self.sizedTall(style.height, style.min_height, style.max_height);
            const words = if (item.container) |which| try self.extentOf(which) else self.blockExtent(self.page.blocks.items[item.block.?]);
            item.least = words.least;
            item.most = words.most;
            if (down) {
                if (self.upright(main_unit)) |given| item.main = self.heldTall(given, least_unit, most_unit);
            } else if (self.resolved(main_unit, wide)) |given| {
                item.main = self.held(given, least_unit, most_unit, wide);
            } else {
                item.main = self.held(@min(words.most, wide), least_unit, most_unit, wide);
            }
        }

        /// The rows of a flex container: one, or where it wraps, as many as
        /// its items need, each filled from its start with the items that
        /// fit; every row then fitted to the room.
        fn flexRows(self: *Self, rows: *std.ArrayList(Row), items: []Item, wrap: bool, justify: page_mod.BoxStyle.Justify, wide: i32, between: i32) Error!void {
            var first: usize = 0;
            while (first < items.len) {
                var end = first + 1;
                var taken = items[first].main.?;
                while (end < items.len and (!wrap or taken + between + items[end].main.? <= wide)) : (end += 1) {
                    taken += between + items[end].main.?;
                }
                fitRow(items[first..end], justify, wide, between);
                try rows.append(self.gpa, .{ .first = first, .end = end });
                first = end;
            }
        }

        /// The rows of a grid: its items in the order they come, each in
        /// the next column, or the next columns where it spans more, and on
        /// a new row where the columns run out.
        fn gridRows(self: *Self, rows: *std.ArrayList(Row), items: []Item, tracks: page_mod.Tracks, wide: i32, between: i32) Error!void {
            const widths = try self.columnsOf(tracks, items.len, wide, between);
            defer self.gpa.free(widths);
            var first: usize = 0;
            var column: usize = 0;
            var along: i32 = 0;
            var at: usize = 0;
            while (at < items.len) {
                const item = &items[at];
                const span = @min(@as(usize, item.style.span), widths.len);
                if (column + span > widths.len and column > 0) {
                    try rows.append(self.gpa, .{ .first = first, .end = at });
                    first = at;
                    column = 0;
                    along = 0;
                    continue;
                }
                item.along = along;
                item.main = sum(widths[column..][0..span]) + between * @as(i32, @intCast(span - 1));
                along += item.main.? + between;
                column += span;
                at += 1;
                if (column >= widths.len) {
                    try rows.append(self.gpa, .{ .first = first, .end = at });
                    first = at;
                    column = 0;
                    along = 0;
                }
            }
            if (first < items.len) try rows.append(self.gpa, .{ .first = first, .end = items.len });
        }

        /// How wide each of a grid's columns is: the lengths as they say,
        /// and the shares dividing what the lengths and the gaps leave. As
        /// many of one least width as fit, where the grid says that, though
        /// no more than it has items to fill; one column the width of the
        /// grid where it names none this reads.
        fn columnsOf(self: *Self, tracks: page_mod.Tracks, items: usize, wide: i32, between: i32) Error![]i32 {
            if (self.resolved(tracks.fit, wide)) |least| {
                const each = @max(least, 1);
                const fit: usize = @intCast(@max(@divTrunc(wide + between, each + between), 1));
                const count = @max(@min(fit, items), 1);
                const widths = try self.gpa.alloc(i32, count);
                @memset(widths, @divTrunc(wide - between * @as(i32, @intCast(count - 1)), @as(i32, @intCast(count))));
                return widths;
            }
            const named = tracks.named.slice();
            const widths = try self.gpa.alloc(i32, @max(named.len, 1));
            if (named.len == 0) {
                widths[0] = wide;
                return widths;
            }
            var fixed: i32 = between * @as(i32, @intCast(named.len - 1));
            var shares: f32 = 0;
            for (named) |track| switch (track) {
                .length => |unit| if (self.resolved(unit, wide)) |length| {
                    fixed += length;
                } else {
                    shares += 1;
                },
                .share => |share| shares += share,
            };
            const left: f32 = @floatFromInt(@max(wide - fixed, 0));
            for (named, widths) |track, *width| {
                const share: f32 = switch (track) {
                    .share => |share| share,
                    .length => |unit| if (self.resolved(unit, wide)) |length| {
                        width.* = length;
                        continue;
                    } else 1,
                };
                width.* = if (shares > 0) @intFromFloat(@round(left * share / shares)) else 0;
            }
            return widths;
        }

        /// What a box's words would take at the least, which is its widest
        /// word, and at the most, which is its longest line, with the room
        /// the box keeps on its sides: what an item that says no width
        /// starts from. Found once for each box and kept, since a box asks
        /// it of every box it holds.
        fn extentOf(self: *Self, index: u32) Error!Extent {
            if (index < self.extents.len) {
                if (self.extents[index]) |known| return known;
            }
            const style = self.page.containers.items[index].style;
            var items = try self.gather(index);
            defer items.deinit(self.gpa);
            const sideways = style.display == .grid or (style.display == .flex and style.direction == .row);
            const between = self.fixedOf(style.gap) orelse 0;
            var out = Extent{};
            for (items.items, 0..) |item, count| {
                const held_by = if (item.container) |which| try self.extentOf(which) else self.blockExtent(self.page.blocks.items[item.block.?]);
                const fixed = if (item.container != null) self.fixedOf(item.style.width) else null;
                const least = fixed orelse held_by.least;
                const most = fixed orelse held_by.most;
                const before: i32 = if (count > 0) between else 0;
                if (sideways) {
                    out.most += most + before;
                    // A row that cannot wrap needs every item's least at once.
                    out.least = if (style.wrap or style.display == .grid) @max(out.least, least) else out.least + least + before;
                } else {
                    out.least = @max(out.least, least);
                    out.most = @max(out.most, most);
                }
            }
            const kept = self.sidesOf(style);
            out.least += kept;
            out.most += kept;
            if (index < self.extents.len) self.extents[index] = out;
            return out;
        }

        /// The room a box keeps on its two sides, in pixels where it says
        /// them in pixels: its margin, its padding and its lines.
        fn sidesOf(self: *const Self, style: page_mod.BoxStyle) i32 {
            const units = [_]page_mod.Unit{
                style.margin.left,       style.margin.right,       style.padding.left, style.padding.right,
                style.border.left.width, style.border.right.width,
            };
            var total: i32 = 0;
            for (units) |unit| total += self.fixedOf(unit) orelse 0;
            return total;
        }

        /// A length in pixels where it is one on its own, and nothing where
        /// it is a share of something not known yet.
        fn fixedOf(self: *const Self, unit: page_mod.Unit) ?i32 {
            return switch (unit) {
                .px, .em, .rem => self.resolved(unit, 0),
                .auto, .percent, .vw, .vh => null,
            };
        }

        /// What one block's words would take at the least and at the most,
        /// stepped in as deep as it sits. A table is taken to want the whole
        /// window, and a rule nothing.
        fn blockExtent(self: *const Self, block: Block) Extent {
            const indent = @as(i32, block.depth) * self.spacing.indent;
            var out: Extent = switch (block.kind) {
                .table => .{ .least = 0, .most = self.viewport.w },
                .rule => .{},
                else => self.extentOfRuns(self.page.runsOf(block), self.viewport.w),
            };
            out.least += indent;
            out.most += indent;
            return out;
        }

        /// What a flex container holds, in the order it comes: each box
        /// among its blocks, and each block of its own between them. Words
        /// of its own that no element holds are an item of their own, as a
        /// browser makes one.
        fn gather(self: *Self, index: u32) Error!std.ArrayList(Item) {
            var items: std.ArrayList(Item) = .empty;
            errdefer items.deinit(self.gpa);
            // The boxes out of the flow go last, since they are no items of
            // a row but are set over its start.
            var lifted: std.ArrayList(Item) = .empty;
            defer lifted.deinit(self.gpa);
            const span = self.owns(index);
            var kids = self.page.childrenOf(index);
            var kid = kids.next();
            var at = span.first;
            while (at < span.end) {
                var which: ?u32 = null;
                while (kid) |next| {
                    const there = self.owns(next);
                    if (there.end <= at) {
                        kid = kids.next();
                        continue;
                    }
                    if (there.first > at) break;
                    which = next;
                    kid = kids.next();
                    break;
                }
                if (which) |next| {
                    const style = self.page.containers.items[next].style;
                    try (if (style.lifted()) &lifted else &items).append(self.gpa, .{ .container = next, .style = style });
                    at = @max(at, self.owns(next).end);
                    continue;
                }
                try items.append(self.gpa, .{ .block = at });
                at += 1;
            }
            try items.appendSlice(self.gpa, lifted.items);
            return items;
        }

        /// Set what one flex item holds, in a box `width` wide from `x`.
        fn setItem(self: *Self, item: *const Item, x: i32, width: i32) Error!Laid {
            if (item.container) |which| return self.container(which, x, width, true);
            if (item.block) |which| {
                const keep_left = self.left;
                const keep_right = self.right;
                defer {
                    self.left = keep_left;
                    self.right = keep_right;
                }
                self.left = x;
                self.right = x + width;
                try self.layBlock(which);
            }
            return .{};
        }

        /// Move the lines of one item, and the words on them, to where the
        /// item goes.
        fn shift(self: *Self, item: Item, by_x: i32, by_y: i32) void {
            for (self.out.lines.items[item.first..][0..item.lines]) |*line| {
                line.y += by_y;
                for (self.out.frags.items[line.first..][0..line.count]) |*frag| frag.x += by_x;
            }
            for (self.out.fills.items[item.fills_first..][0..item.fills]) |*fill| {
                fill.area.x += by_x;
                fill.area.y += by_y;
            }
        }

        /// What a length says in pixels, where it says: nothing where a page
        /// says `auto`, or a unit this browser does not read.
        fn resolved(self: *const Self, unit: page_mod.Unit, base: i32) ?i32 {
            const value: f32 = switch (unit) {
                .auto => return null,
                .px => |px| px,
                .em => |ems| ems * EM,
                .rem => |ems| ems * (self.page.root_text orelse EM),
                .percent => |share| share / 100 * @as(f32, @floatFromInt(base)),
                .vw => |share| share / 100 * @as(f32, @floatFromInt(self.viewport.w)),
                .vh => |share| share / 100 * @as(f32, @floatFromInt(self.viewport.h)),
            };
            return @intFromFloat(@round(value));
        }

        /// What a length down the page says in pixels: as `resolved`, but a
        /// share of a height not known is nothing, as a browser reads a
        /// share of a box that is as tall as its words.
        fn upright(self: *const Self, unit: page_mod.Unit) ?i32 {
            return switch (unit) {
                .percent => null,
                else => self.resolved(unit, self.viewport.h),
            };
        }

        /// `size` held between the least and most a box says down the page.
        fn heldTall(self: *const Self, size: i32, least: page_mod.Unit, most: page_mod.Unit) i32 {
            var value = size;
            if (self.upright(least)) |low| value = @max(value, low);
            if (self.upright(most)) |high| value = @min(value, high);
            return value;
        }

        /// What a box is given down the page: the height it says, held
        /// between the least and most it says. Nothing where it says no
        /// height, or says a share of a height not known.
        fn sizedTall(self: *const Self, unit: page_mod.Unit, least: page_mod.Unit, most: page_mod.Unit) ?i32 {
            const size = self.upright(unit) orelse return null;
            return self.heldTall(size, least, most);
        }

        /// `size` held between the least and most a box says, where it says.
        fn held(self: *const Self, size: i32, least: page_mod.Unit, most: page_mod.Unit, base: i32) i32 {
            var value = size;
            if (self.resolved(least, base)) |low| value = @max(value, low);
            if (self.resolved(most, base)) |high| value = @min(value, high);
            return value;
        }

        /// What a box is given on one axis: the length it says, held between
        /// the least and most it says. Nothing where it says no length,
        /// whatever least or most it says: those hold what it comes to.
        fn sized(self: *const Self, unit: page_mod.Unit, least: page_mod.Unit, most: page_mod.Unit, base: i32) ?i32 {
            const size = self.resolved(unit, base) orelse return null;
            return self.held(size, least, most, base);
        }

        /// Say which of the page's blocks each of the boxes it kept holds,
        /// and whether together they hold the whole of it: only then is the
        /// page set box by box. A page that kept none, or none that ask for
        /// box layout, keeps the column of blocks it has always had.
        fn cover(self: *Self) bool {
            const boxes = self.page.containers.items;
            if (boxes.len == 0) return false;
            var asked = false;
            for (boxes) |each| {
                if (wantsBox(each)) asked = true;
            }
            if (!asked) return false;

            const spans = self.gpa.alloc(Owns, boxes.len) catch return false;
            @memset(spans, .{ .first = std.math.maxInt(u32), .end = 0 });
            // Every block is held by the box it was opened in and by every
            // box that holds that one.
            for (self.page.blocks.items, 0..) |block, index| {
                var at = block.owner;
                for (0..spans.len + 1) |_| {
                    if (at >= spans.len) break;
                    const at_index: u32 = @intCast(index);
                    spans[at].first = @min(spans[at].first, at_index);
                    spans[at].end = @max(spans[at].end, at_index + 1);
                    at = boxes[at].parent orelse break;
                }
            }
            for (spans) |*span| {
                if (span.first > span.end) span.* = .{};
            }
            self.spans = spans;
            self.extents = self.gpa.alloc(?Extent, boxes.len) catch return false;
            @memset(self.extents, null);
            return spans[0].first == 0 and spans[0].end == self.page.blocks.items.len;
        }

        /// A table too wide to set as a grid: its cells one after another, a
        /// row's close together and the rows apart.
        fn linear(self: *Self, cells: []const page_mod.Cell) Error!void {
            for (cells, 0..) |cell, i| {
                if (i > 0) self.y += if (cell.row != cells[i - 1].row) self.spacing.paragraph else self.spacing.item;
                self.leads = true;
                self.alignment = cell.alignment;
                self.startLine();
                try self.flow(cell.first, cell.first + cell.count);
                try self.endLine(false);
            }
        }
    };
}

/// What a cell's words need at the least and would take at the most.
const Extent = struct { least: i32 = 0, most: i32 = 0 };

/// Which of the page's blocks one of the boxes it kept holds: those from
/// `first` up to `end`, which is past the last of them.
const Owns = struct { first: u32 = 0, end: u32 = 0 };

/// The items of one row of a flex or grid container: those from `first` up
/// to `end`, among the container's.
const Row = struct { first: usize, end: usize };

/// A floated box the words beside it go around: its sides, how far down it
/// reaches, and which side it floats to.
const Afloat = struct { left: i32, right: i32, bottom: i32, side: page_mod.BoxStyle.Float };

/// How many floated boxes the words go around at once. A page with more
/// beside one another is a row of pictures, whose words come below.
const FLOATS_MAX = 8;

/// Grow a row's items into the room it leaves over, in proportion to how
/// each grows, or shrink them to what it lacks, in proportion to how each
/// shrinks and how long it is, though not past its widest word; then set
/// each along the row as `justify` says.
fn fitRow(row: []Item, justify: page_mod.BoxStyle.Justify, wide: i32, between: i32) void {
    const gaps = between * @as(i32, @intCast(row.len - 1));
    var taken: i32 = gaps;
    var growth: f32 = 0;
    var weight: f32 = 0;
    for (row) |item| {
        taken += item.main.?;
        growth += item.grow;
        weight += item.shrink * @as(f32, @floatFromInt(item.main.?));
    }
    const free = wide - taken;
    if (free > 0 and growth > 0) {
        for (row) |*item| item.main.? += @intFromFloat(@round(@as(f32, @floatFromInt(free)) * item.grow / growth));
    } else if (free < 0 and weight > 0) {
        for (row) |*item| {
            const cut: i32 = @intFromFloat(@round(@as(f32, @floatFromInt(-free)) * item.shrink * @as(f32, @floatFromInt(item.main.?)) / weight));
            item.main = @max(item.main.? - cut, @min(item.least, item.main.?));
        }
    }
    var total: i32 = gaps;
    for (row) |item| total += item.main.?;
    const left = @max(wide - total, 0);
    var along: i32 = switch (justify) {
        .start, .between => 0,
        .center => @divTrunc(left, 2),
        .end => left,
    };
    const extra: i32 = if (justify == .between and row.len > 1) @divTrunc(left, @as(i32, @intCast(row.len - 1))) else 0;
    for (row) |*item| {
        item.along = along;
        along += item.main.? + between + extra;
    }
}

/// One item of a flex container, before it is put where it goes: the box it
/// is, or the one block of the container's own words it is; what it is given
/// along the container's main axis, `main`, and across it, `cross`, where it
/// is given anything; and what its words came to, `wide` and `tall`, set
/// from `x` and `y`, before they were moved to where it goes.
/// A box out of the flow waiting to be set: which of the page's boxes it is,
/// and where the flow had reached when it was met, which is where a side the
/// page leaves unsaid keeps it.
const Waiting = struct { box: u32, x: i32, room: i32, y: i32 };

/// How much of a layout was written before something was set, so that what
/// it came to can be moved to where it goes.
const Written = struct {
    lines: usize,
    fills: usize,
    boxes: usize,
    placed: usize,
    tables: usize,
};

const Item = struct {
    container: ?u32 = null,
    block: ?u32 = null,
    style: page_mod.BoxStyle = .{},
    main: ?i32 = null,
    cross: ?i32 = null,
    /// What its words would take at the least and at the most.
    least: i32 = 0,
    most: i32 = 0,
    /// How it takes room left over and gives up room lacking, in proportion
    /// to the others in its row.
    grow: f32 = 0,
    shrink: f32 = 1,
    /// Where it goes along its row, from the row's start.
    along: i32 = 0,
    wide: i32 = 0,
    tall: i32 = 0,
    x: i32 = 0,
    y: i32 = 0,
    first: usize = 0,
    lines: usize = 0,
    /// The grounds painted for the boxes it holds, which move with it.
    fills_first: usize = 0,
    fills: usize = 0,
    /// What setting its box came to.
    laid: Laid = .{},
};

/// The columns a cell spans, from the first to past the last, kept inside
/// the table's.
const Span = struct { start: usize, end: usize };

fn spanOf(cell: page_mod.Cell, columns: usize) Span {
    const start = @min(@as(usize, cell.column), columns - 1);
    return .{ .start = start, .end = @max(@min(@as(usize, cell.column) + cell.across, columns), start + 1) };
}

/// Widen `columns`, which a cell spans, by what the cell needs past their
/// sum: shared evenly, the last taking what does not divide.
fn spread(columns: []i32, needs: i32) void {
    const short = needs - sum(columns);
    if (short <= 0) return;
    const count: i32 = @intCast(columns.len);
    for (columns) |*width| width.* += @divTrunc(short, count);
    columns[columns.len - 1] += @rem(short, count);
}

fn sum(values: []const i32) i32 {
    var total: i32 = 0;
    for (values) |value| total += value;
    return total;
}

fn topAbove(_: void, a: Line, b: Line) bool {
    return a.y < b.y;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

/// Every byte six pixels wide; a body line eighteen tall, a heading's
/// twenty-four.
const Fixed = struct {
    pub fn width(_: Fixed, _: Face, bytes: []const u8) i32 {
        return @intCast(bytes.len * 6);
    }
    pub fn height(_: Fixed, face: Face) i32 {
        return if (face == .heading) 24 else 18;
    }
    pub fn ascent(_: Fixed, face: Face) i32 {
        return if (face == .heading) 18 else 14;
    }
    pub fn fit(_: Fixed, _: Face, bytes: []const u8, room: i32) usize {
        return @min(bytes.len, @as(usize, @intCast(@max(room, 0))) / 6);
    }
    pub fn control(_: Fixed, _: *const Page, which: page_mod.Control) Size {
        return switch (which.kind) {
            .line => |line| .{ .w = @as(i32, line.letters) * 6, .h = 24 },
            .submit, .reset => .{ .w = 30, .h = 24 },
            .tick => .{ .w = 24, .h = 24 },
            .choose => .{ .w = 60, .h = 24 },
            .hidden => .{ .w = 0, .h = 0 },
        };
    }
    /// The size the page gives, or thirty by twenty, fitted to the room and
    /// keeping its shape.
    pub fn picture(_: Fixed, page: *const Page, index: u16, room: i32) Size {
        const which = page.pictures.items[index];
        const w: i32 = which.width orelse 30;
        const h: i32 = which.height orelse 20;
        if (w <= room) return .{ .w = w, .h = h };
        return .{ .w = room, .h = @divTrunc(h * room, w) };
    }
};

const eighteen = Spacing.forLine(18);

const Built = struct {
    page: Page = .{},
    layout: Layout = .{},

    fn deinit(self: *Built) void {
        self.layout.deinit(testing.allocator);
        self.page.deinit(testing.allocator);
    }

    fn fragText(self: *const Built, frag: Frag) []const u8 {
        const words = frag.shape.words;
        return self.page.text.items[words.start..][0..words.len];
    }

    fn line(self: *const Built, index: usize) []const Frag {
        return self.layout.fragsOf(self.layout.lines.items[index]);
    }
};

fn paragraph(text: []const u8, width: i32) !Built {
    var b = Built{};
    var builder = page_mod.Builder{ .gpa = testing.allocator, .page = &b.page };
    try builder.words(text);
    try builder.finish();
    b.layout = try build(testing.allocator, &b.page, width, eighteen, Fixed{});
    return b;
}

test "words that fit are one line and one fragment" {
    var b = try paragraph("hello world", 600);
    defer b.deinit();
    try testing.expectEqual(@as(usize, 1), b.layout.lines.items.len);
    try testing.expectEqual(@as(usize, 1), b.line(0).len);
    try testing.expectEqualStrings("hello world", b.fragText(b.line(0)[0]));
    try testing.expectEqual(@as(i32, 66), b.line(0)[0].width);
}

test "words wrap at the width, and no line ends in a space" {
    var b = try paragraph("aaaa bbbb cccc", 60);
    defer b.deinit();
    try testing.expectEqual(@as(usize, 2), b.layout.lines.items.len);
    try testing.expectEqualStrings("aaaa bbbb", b.fragText(b.line(0)[0]));
    try testing.expectEqual(@as(i32, 54), b.line(0)[0].width);
    try testing.expectEqualStrings("cccc", b.fragText(b.line(1)[0]));
    try testing.expectEqual(@as(i32, 0), b.line(1)[0].x);
    try testing.expectEqual(@as(i32, 18), b.layout.lines.items[1].y);
}

test "a word longer than the line is cut where the line runs out" {
    var b = try paragraph("abcdefghijklmnop", 60);
    defer b.deinit();
    try testing.expectEqual(@as(usize, 2), b.layout.lines.items.len);
    try testing.expectEqualStrings("abcdefghij", b.fragText(b.line(0)[0]));
    try testing.expectEqualStrings("klmnop", b.fragText(b.line(1)[0]));
}

test "a break ends a line, two make an empty one, and one at the end adds nothing" {
    var b = Built{};
    defer b.deinit();
    var builder = page_mod.Builder{ .gpa = testing.allocator, .page = &b.page };
    try builder.words("one");
    try builder.lineBreak();
    try builder.lineBreak();
    try builder.words("two");
    try builder.lineBreak();
    try builder.finish();
    b.layout = try build(testing.allocator, &b.page, 600, eighteen, Fixed{});

    try testing.expectEqual(@as(usize, 3), b.layout.lines.items.len);
    try testing.expectEqualStrings("one", b.fragText(b.line(0)[0]));
    try testing.expectEqual(@as(usize, 0), b.line(1).len);
    try testing.expectEqual(@as(i32, 18), b.layout.lines.items[1].height);
    try testing.expectEqualStrings("two", b.fragText(b.line(2)[0]));
}

test "blocks stack with their gaps, and a heading is as tall as its face" {
    var b = Built{};
    defer b.deinit();
    var builder = page_mod.Builder{ .gpa = testing.allocator, .page = &b.page };
    try builder.boundary(.{ .kind = .heading });
    builder.look.face = .heading;
    try builder.words("Title");
    builder.look.face = .body;
    try builder.boundary(.{});
    try builder.words("First.");
    try builder.boundary(.{});
    try builder.words("Second.");
    try builder.finish();
    b.layout = try build(testing.allocator, &b.page, 600, eighteen, Fixed{});

    const lines = b.layout.lines.items;
    try testing.expectEqual(@as(usize, 3), lines.len);
    try testing.expectEqual(@as(i32, 24), lines[0].height);
    try testing.expectEqual(@as(i32, 18), lines[0].baseline);
    try testing.expectEqual(@as(i32, 24 + eighteen.below_heading), lines[1].y);
    try testing.expectEqual(lines[1].y + 18 + eighteen.paragraph, lines[2].y);
    try testing.expectEqual(lines[2].y + 18, b.layout.height);
}

test "a list's entries step in and stay close" {
    var b = Built{};
    defer b.deinit();
    var builder = page_mod.Builder{ .gpa = testing.allocator, .page = &b.page };
    try builder.boundary(.{ .kind = .item, .depth = 1, .marker = .bullet });
    try builder.words("one");
    try builder.boundary(.{ .kind = .item, .depth = 1, .marker = .bullet });
    try builder.words("two");
    try builder.finish();
    b.layout = try build(testing.allocator, &b.page, 600, eighteen, Fixed{});

    const lines = b.layout.lines.items;
    try testing.expectEqual(eighteen.indent, b.line(0)[0].x);
    try testing.expect(lines[0].leads and lines[1].leads);
    try testing.expectEqual(lines[0].y + 18 + eighteen.item, lines[1].y);
}

test "preformatted text keeps its spaces and wraps a letter at a time" {
    var b = Built{};
    defer b.deinit();
    var builder = page_mod.Builder{ .gpa = testing.allocator, .page = &b.page };
    try builder.boundary(.{ .kind = .preformatted });
    try builder.words("a  b cdefgh");
    try builder.finish();
    // Ten letters of room once the band's inset is off both sides.
    b.layout = try build(testing.allocator, &b.page, 60 + 2 * eighteen.inset, eighteen, Fixed{});

    try testing.expectEqual(@as(usize, 2), b.layout.lines.items.len);
    try testing.expectEqualStrings("a  b cdefg", b.fragText(b.line(0)[0]));
    try testing.expectEqualStrings("h", b.fragText(b.line(1)[0]));
    try testing.expectEqual(eighteen.inset, b.line(0)[0].x);
}

test "the first line on screen is found by halving" {
    var b = try paragraph("aaaa bbbb cccc dddd eeee ffff", 30);
    defer b.deinit();
    // Five letters a line: one word each, eighteen pixels apart.
    try testing.expectEqual(@as(usize, 6), b.layout.lines.items.len);
    try testing.expectEqual(@as(usize, 0), b.layout.lineAt(0));
    try testing.expectEqual(@as(usize, 0), b.layout.lineAt(17));
    try testing.expectEqual(@as(usize, 1), b.layout.lineAt(18));
    try testing.expectEqual(@as(usize, 3), b.layout.lineAt(60));
    try testing.expectEqual(@as(usize, 6), b.layout.lineAt(10_000));
}

test "a line breaks at a space, never where a link meets the text after it" {
    var b = Built{};
    defer b.deinit();
    var builder = page_mod.Builder{ .gpa = testing.allocator, .page = &b.page };
    try builder.words("aaaa bbbb ");
    builder.link = try builder.addLink("https://a.org/", .elsewhere);
    builder.look.ink = .link;
    try builder.words("cccc");
    builder.link = null;
    builder.look.ink = .text;
    try builder.words("; dd");
    try builder.finish();
    // Fourteen letters a line: "aaaa bbbb cccc" fits exactly, and the
    // semicolon after the link belongs to its last word.
    b.layout = try build(testing.allocator, &b.page, 84, eighteen, Fixed{});

    try testing.expectEqual(@as(usize, 2), b.layout.lines.items.len);
    try testing.expectEqualStrings("aaaa bbbb", b.fragText(b.line(0)[0]));
    const second = b.line(1);
    try testing.expectEqualStrings("cccc", b.fragText(second[0]));
    try testing.expectEqualStrings("; dd", b.fragText(second[1]));
    try testing.expectEqual(@as(i32, 24), second[1].x);
}

test "a control sits among the words as a word does, and its line is as tall as it is" {
    var b = Built{};
    defer b.deinit();
    var builder = page_mod.Builder{ .gpa = testing.allocator, .page = &b.page };
    try builder.words("Find ");
    try builder.addControl(.{ .line = .{ .letters = 10 } }, "q", "", .{});
    try builder.words(" now");
    try builder.finish();
    b.layout = try build(testing.allocator, &b.page, 600, eighteen, Fixed{});

    try testing.expectEqual(@as(usize, 1), b.layout.lines.items.len);
    // A body line's descent is four, so a control twenty-four tall reaches
    // twenty above the baseline.
    const line = b.layout.lines.items[0];
    try testing.expectEqual(@as(i32, 20), line.baseline);
    try testing.expectEqual(@as(i32, 24), line.height);
    const frags = b.line(0);
    try testing.expectEqual(@as(usize, 3), frags.len);
    try testing.expectEqual(@as(i32, 30), frags[1].x);
    try testing.expectEqual(@as(i32, 60), frags[1].width);
    try testing.expectEqualStrings(" now", b.fragText(frags[2]));
}

test "a picture stands on the line as a word does, fitted to the column" {
    var b = Built{};
    defer b.deinit();
    var builder = page_mod.Builder{ .gpa = testing.allocator, .page = &b.page };
    try builder.words("see ");
    try builder.addPicture("https://a.org/a.png", "", 60, 40, false);
    try builder.words(" wide");
    try builder.addPicture("https://a.org/b.png", "", 1200, 600, false);
    try builder.finish();
    b.layout = try build(testing.allocator, &b.page, 600, eighteen, Fixed{});

    const lines = b.layout.lines.items;
    try testing.expectEqual(@as(usize, 2), lines.len);
    // The small one after the first word, standing where the words' descent
    // ends: the line is as tall as it and that descent.
    const first = b.line(0);
    try testing.expectEqual(@as(i32, 24), first[1].x);
    try testing.expectEqual(@as(i32, 60), first[1].width);
    try testing.expectEqual(Frag.Shape{ .box = 40 }, first[1].shape);
    try testing.expectEqual(@as(i32, 40), lines[0].height);
    // The wide one on a line of its own, as wide as the column and as tall as
    // its shape then makes it.
    const second = b.line(1);
    try testing.expectEqual(@as(i32, 600), second[0].width);
    try testing.expectEqual(Frag.Shape{ .box = 300 }, second[0].shape);
    try testing.expectEqual(@as(i32, 300), lines[1].height);
}

test "a block's lines lean where it says, by the room each leaves" {
    var b = Built{};
    defer b.deinit();
    var builder = page_mod.Builder{ .gpa = testing.allocator, .page = &b.page };
    try builder.boundary(.{ .alignment = .center });
    try builder.words("abcd");
    try builder.boundary(.{ .alignment = .end });
    try builder.words("ab");
    try builder.finish();
    b.layout = try build(testing.allocator, &b.page, 60, eighteen, Fixed{});

    // Ten letters of room: four in the middle leave three either side, and
    // two at the end leave eight before them.
    try testing.expectEqual(@as(i32, 18), b.line(0)[0].x);
    try testing.expectEqual(@as(i32, 48), b.line(1)[0].x);
}

/// A table of words, a row a slice, set as a grid.
fn tableOf(b: *Built, rows: []const []const []const u8) !void {
    var builder = page_mod.Builder{ .gpa = testing.allocator, .page = &b.page };
    try builder.beginTable();
    for (rows) |row| {
        builder.beginRow();
        for (row) |words| {
            try builder.beginCell(.{});
            try builder.words(words);
        }
    }
    try builder.endTable();
    try builder.finish();
}

test "a table's columns are as wide as their widest cells where they fit" {
    var b = Built{};
    defer b.deinit();
    try tableOf(&b, &.{ &.{ "ab", "abcdef" }, &.{ "a", "b" } });
    b.layout = try build(testing.allocator, &b.page, 600, eighteen, Fixed{});

    // Four between each cell's words and its edges, and a rule of one
    // between the cells and around them: 1 + 4 + 12 + 4 + 1 + 4 + 36 + 4 + 1.
    try testing.expectEqual(@as(i32, 67), b.layout.tables.items[0].area.w);
    // The first row's cells stand side by side, and the second's below them.
    const lines = b.layout.lines.items;
    try testing.expectEqual(@as(usize, 4), lines.len);
    try testing.expectEqual(lines[0].y, lines[1].y);
    try testing.expectEqual(@as(i32, 5), b.line(0)[0].x);
    try testing.expectEqual(@as(i32, 26), b.line(1)[0].x);
    try testing.expect(lines[2].y > lines[0].y);
    // A point in the first row finds its lines.
    try testing.expectEqual(@as(usize, 0), b.layout.lineAt(lines[0].y + 1));
}

test "a table narrower than its words shares the room, and one too narrow reads a cell at a time" {
    var b = Built{};
    defer b.deinit();
    try tableOf(&b, &.{&.{ "aa bb", "cc dd ee" }});
    // Fifty-four for the words: twenty-four they need, thirty more shared by
    // how much more each would take, eighteen to thirty-six.
    b.layout = try build(testing.allocator, &b.page, 73, eighteen, Fixed{});
    const boxes = b.layout.boxes.items;
    try testing.expectEqual(@as(i32, 22 + 8), boxes[0].area.w);
    try testing.expectEqual(@as(i32, 32 + 8), boxes[1].area.w);

    // Words longer than a block's least room is wide, rules and padding and
    // all, read a cell at a time.
    var narrow = Built{};
    defer narrow.deinit();
    try tableOf(&narrow, &.{&.{ "aaaaaaa", "bbbbbbb" }});
    narrow.layout = try build(testing.allocator, &narrow.page, 30, eighteen, Fixed{});
    try testing.expectEqual(@as(usize, 0), narrow.layout.tables.items.len);
    const lines = narrow.layout.lines.items;
    try testing.expect(lines.len >= 2 and lines[1].y > lines[0].y);
}

test "a place in the page is found again once the page is laid out anew" {
    var b = try paragraph("aaaa bbbb cccc dddd eeee ffff", 30);
    defer b.deinit();
    // One word a line: the fourth begins with the fourth word.
    const mark = b.layout.markAt(3 * 18 + 5).?;
    try testing.expectEqual(@as(i32, 3 * 18), mark.y);

    // Twice as wide, two words a line: the fourth word ends the second.
    b.layout.deinit(testing.allocator);
    b.layout = try build(testing.allocator, &b.page, 60, eighteen, Fixed{});
    try testing.expectEqual(@as(?i32, 18), b.layout.lineOf(mark.place));
}

/// One thing a flex container holds in a page built for a test: words of its
/// own, or a box of the page's with words in it and a style of its own.
const Held = struct {
    words: []const u8,
    style: page_mod.BoxStyle = .{},
    ground: page_mod.Swatch = .none,
    /// Words no element holds, which are held by the container itself.
    own: bool = false,
};

/// A page of paragraphs, each in the box the page keeps for it, and all of
/// them in one container at the page's root, `wide` pixels wide.
fn flexed(wide: i32, container: page_mod.BoxStyle, held: []const Held) !Built {
    var b = Built{};
    var builder = page_mod.Builder{ .gpa = testing.allocator, .page = &b.page };
    try b.page.containers.append(testing.allocator, .{ .style = container });
    for (held) |item| {
        if (item.own) continue;
        const index: u32 = @intCast(b.page.containers.items.len);
        try b.page.containers.append(testing.allocator, .{ .style = item.style, .ground = item.ground, .parent = 0, .end = index + 1 });
    }
    b.page.containers.items[0].end = @intCast(b.page.containers.items.len);
    var box: u32 = 1;
    for (held) |item| {
        builder.owner = if (item.own) 0 else box;
        if (!item.own) box += 1;
        try builder.boundary(.{});
        try builder.words(item.words);
    }
    try builder.finish();
    b.layout = try build(testing.allocator, &b.page, wide, eighteen, Fixed{});
    return b;
}

const flex = page_mod.BoxStyle{ .display = .flex };

test "a flex container sets its boxes in a row, with the gap it says between them" {
    // Two letters a box: twelve pixels, and ten between them.
    var b = try flexed(200, .{ .display = .flex, .gap = .{ .px = 10 } }, &.{
        .{ .words = "aa" }, .{ .words = "bb" }, .{ .words = "cc" },
    });
    defer b.deinit();
    const placed = b.layout.placed.items;
    try testing.expectEqual(@as(usize, 3), placed.len);
    for (placed, [_]i32{ 0, 22, 44 }) |item, x| {
        try testing.expectEqual(x, item.area.x);
        try testing.expectEqual(@as(i32, 12), item.area.w);
        try testing.expectEqual(@as(i32, 0), item.area.y);
        try testing.expectEqual(@as(i32, 18), item.area.h);
    }
    // Every word stands beside the one before it, on the same line.
    try testing.expectEqual(@as(usize, 3), b.layout.lines.items.len);
    for (b.layout.lines.items) |line| try testing.expectEqual(@as(i32, 0), line.y);
    try testing.expectEqual(@as(i32, 0), b.line(0)[0].x);
    try testing.expectEqual(@as(i32, 22), b.line(1)[0].x);
    try testing.expectEqual(@as(i32, 18), b.layout.height);
}

test "a column stacks its items down the page" {
    var b = try flexed(200, .{ .display = .flex, .direction = .column, .gap = .{ .px = 4 } }, &.{
        .{ .words = "aa" }, .{ .words = "bb" },
    });
    defer b.deinit();
    const placed = b.layout.placed.items;
    try testing.expectEqual(@as(i32, 0), placed[0].area.y);
    try testing.expectEqual(@as(i32, 22), placed[1].area.y);
    try testing.expectEqual(@as(i32, 18), placed[0].area.h);
    try testing.expectEqual(@as(i32, 40), b.layout.height);
    // Each is as wide as the room, and its words start at its left.
    try testing.expectEqual(@as(i32, 200), placed[0].area.w);
}

test "what an item is given: pixels, a share, or a share of the window, held as it says" {
    var b = try flexed(200, flex, &.{
        .{ .words = "aa", .style = .{ .width = .{ .px = 50 } } },
        .{ .words = "bb", .style = .{ .width = .{ .percent = 25 } } },
        .{ .words = "cc", .style = .{ .width = .{ .vw = 10 } } },
        .{ .words = "dd", .style = .{ .min_width = .{ .px = 40 } } },
        .{ .words = "ee", .style = .{ .width = .{ .px = 60 }, .max_width = .{ .px = 30 } } },
    });
    defer b.deinit();
    const placed = b.layout.placed.items;
    try testing.expectEqual(@as(usize, 5), placed.len);
    for (placed, [_]i32{ 0, 50, 100, 120, 160 }) |item, x| try testing.expectEqual(x, item.area.x);
    for (placed, [_]i32{ 50, 50, 20, 40, 30 }) |item, w| try testing.expectEqual(w, item.area.w);
}

test "a flex container is as tall as it says, in a share of the window's height" {
    // Fifty per cent of a window as tall as the column is wide: a hundred.
    var b = try flexed(200, .{ .display = .flex, .min_height = .{ .vh = 50 } }, &.{.{ .words = "aa" }});
    defer b.deinit();
    try testing.expectEqual(@as(i32, 100), b.layout.height);
    try testing.expectEqual(@as(i32, 18), b.layout.placed.items[0].area.h);
}

test "an item's words are set in the width it is given" {
    var b = try flexed(200, flex, &.{.{ .words = "aaaa bbbb", .style = .{ .width = .{ .px = 30 } } }});
    defer b.deinit();
    // Four letters a line at six pixels a letter, so two lines of eighteen.
    try testing.expectEqual(@as(usize, 2), b.layout.lines.items.len);
    try testing.expectEqualStrings("aaaa", b.fragText(b.line(0)[0]));
    const area = b.layout.placed.items[0].area;
    try testing.expectEqual(@as(i32, 30), area.w);
    try testing.expectEqual(@as(i32, 36), area.h);
    try testing.expectEqual(@as(i32, 24), b.line(0)[0].width);
}

test "items are moved along the row as the container says" {
    // Two boxes of twelve: a hundred and seventy-six left over.
    const words = [_]Held{ .{ .words = "aa" }, .{ .words = "bb" } };
    var middle = try flexed(200, .{ .display = .flex, .justify = .center }, &words);
    defer middle.deinit();
    try testing.expectEqual(@as(i32, 88), middle.layout.placed.items[0].area.x);

    var ending = try flexed(200, .{ .display = .flex, .justify = .end }, &words);
    defer ending.deinit();
    try testing.expectEqual(@as(i32, 176), ending.layout.placed.items[0].area.x);

    var apart = try flexed(200, .{ .display = .flex, .justify = .between }, &words);
    defer apart.deinit();
    try testing.expectEqual(@as(i32, 0), apart.layout.placed.items[0].area.x);
    try testing.expectEqual(@as(i32, 188), apart.layout.placed.items[1].area.x);
    // And the words go with them.
    try testing.expectEqual(@as(i32, 188), apart.line(1)[0].x);
}

test "items are moved across the row as the container says" {
    // One line of eighteen beside two of thirty-six.
    var b = try flexed(200, .{ .display = .flex, .items = .center }, &.{
        .{ .words = "aa" },
        .{ .words = "aaaa bbbb", .style = .{ .width = .{ .px = 30 } } },
    });
    defer b.deinit();
    const placed = b.layout.placed.items;
    try testing.expectEqual(@as(i32, 9), placed[0].area.y);
    try testing.expectEqual(@as(i32, 0), placed[1].area.y);
    try testing.expectEqual(@as(i32, 36), b.layout.height);

    var footed = try flexed(200, .{ .display = .flex, .items = .end }, &.{ .{ .words = "aa" }, .{ .words = "aaaa bbbb", .style = .{ .width = .{ .px = 30 } } } });
    defer footed.deinit();
    try testing.expectEqual(@as(i32, 18), footed.layout.placed.items[0].area.y);
}

test "words of a flex container's own are an item of their own" {
    var b = try flexed(200, .{ .display = .flex, .gap = .{ .px = 10 } }, &.{
        .{ .words = "aa" }, .{ .words = "bb", .own = true }, .{ .words = "cc" },
    });
    defer b.deinit();
    const placed = b.layout.placed.items;
    try testing.expectEqual(@as(usize, 3), placed.len);
    try testing.expectEqual(@as(?u32, 1), placed[0].container);
    try testing.expectEqual(@as(?u32, null), placed[1].container);
    for (placed, [_]i32{ 0, 22, 44 }) |item, x| try testing.expectEqual(x, item.area.x);
}

test "items asking for more than the room there is are held to a share of it" {
    // Forty and thirty ask for seventy of the sixty there is: each keeps
    // what it asked for of sixty, and the last takes what does not divide.
    var b = try flexed(60, flex, &.{
        .{ .words = "aa", .style = .{ .width = .{ .px = 40 } } },
        .{ .words = "bb", .style = .{ .width = .{ .px = 30 } } },
    });
    defer b.deinit();
    const placed = b.layout.placed.items;
    try testing.expectEqual(@as(i32, 0), placed[0].area.x);
    try testing.expectEqual(@as(i32, 34), placed[0].area.w);
    try testing.expectEqual(@as(i32, 34), placed[1].area.x);
    try testing.expectEqual(@as(i32, 26), placed[1].area.w);
}

test "a box steps its words in by the room it keeps at its side, and is taller by the room above and below" {
    var b = try flexed(200, .{ .display = .block }, &.{
        .{ .words = "aa", .style = .{ .display = .block, .padding = .{
            .left = .{ .px = 20 },
            .top = .{ .px = 10 },
            .bottom = .{ .px = 10 },
        } } },
    });
    defer b.deinit();
    try testing.expectEqual(@as(i32, 20), b.line(0)[0].x);
    try testing.expectEqual(@as(i32, 10), b.layout.lines.items[0].y);
    try testing.expectEqual(@as(i32, 10 + 18 + 10), b.layout.height);
}

test "the room a box keeps above it stands in place of the browser's own, not on top of it" {
    var b = try flexed(200, .{ .display = .block }, &.{
        .{ .words = "aa" },
        .{ .words = "bb", .style = .{ .display = .block, .margin = .{ .top = .{ .px = 30 } } } },
    });
    defer b.deinit();
    // The first box's line, then the second's, a plain thirty below it: the
    // browser's own room between blocks does not land there as well.
    try testing.expectEqual(@as(usize, 2), b.layout.lines.items.len);
    try testing.expectEqual(@as(i32, 0), b.layout.lines.items[0].y);
    try testing.expectEqual(@as(i32, 18 + 30), b.layout.lines.items[1].y);
}

test "the room a box keeps below it stands in place of the browser's own too, and its padding does not" {
    var spaced = try flexed(200, .{ .display = .block }, &.{
        .{ .words = "aa", .style = .{ .display = .block, .margin = .{ .bottom = .{ .px = 30 } } } },
        .{ .words = "bb" },
    });
    defer spaced.deinit();
    try testing.expectEqual(@as(i32, 18 + 30), spaced.layout.lines.items[1].y);

    // A margin smaller than the browser's own room leaves the browser's.
    var slight = try flexed(200, .{ .display = .block }, &.{
        .{ .words = "aa", .style = .{ .display = .block, .margin = .{ .bottom = .{ .px = 2 } } } },
        .{ .words = "bb" },
    });
    defer slight.deinit();
    try testing.expectEqual(@as(i32, 18 + eighteen.paragraph), slight.layout.lines.items[1].y);

    // Padding is inside the box: the browser's room comes after it in full.
    var padded = try flexed(200, .{ .display = .block }, &.{
        .{ .words = "aa", .style = .{ .display = .block, .padding = .{ .bottom = .{ .px = 30 } } } },
        .{ .words = "bb" },
    });
    defer padded.deinit();
    try testing.expectEqual(@as(i32, 18 + 30 + eighteen.paragraph), padded.layout.lines.items[1].y);
}

test "a box with a ground of its own paints it as far as its padding, and not over its margin" {
    var b = try flexed(200, .{ .display = .block }, &.{
        .{ .words = "aa", .ground = @fromBackingInt(@intCast(1)), .style = .{
            .display = .block,
            .margin = .{ .left = .{ .px = 20 }, .top = .{ .px = 5 } },
            .padding = .{ .left = .{ .px = 10 }, .top = .{ .px = 4 }, .bottom = .{ .px = 6 } },
        } },
    });
    defer b.deinit();
    try testing.expectEqual(@as(usize, 1), b.layout.fills.items.len);
    const fill = b.layout.fills.items[0];
    try testing.expectEqual(@as(page_mod.Swatch, @fromBackingInt(@intCast(1))), fill.ground);
    try testing.expectEqual(@as(i32, 20), fill.area.x);
    try testing.expectEqual(@as(i32, 180), fill.area.w);
    try testing.expectEqual(@as(i32, 5), fill.area.y);
    try testing.expectEqual(@as(i32, 4 + 18 + 6), fill.area.h);
    try testing.expectEqual(@as(i32, 30), b.line(0)[0].x);
    try testing.expectEqual(@as(i32, 9), b.layout.lines.items[0].y);
}

test "a box inside a box with a ground paints its own ground over it, not under it" {
    var b = Built{};
    defer b.deinit();
    var builder = page_mod.Builder{ .gpa = testing.allocator, .page = &b.page };
    // The root, a box in it with a ground and padding, and a box in that
    // with a ground of its own: the child's fill is painted after the
    // parent's, whose height reaches round it.
    try b.page.containers.append(testing.allocator, .{ .style = .{ .display = .block }, .end = 3 });
    try b.page.containers.append(testing.allocator, .{
        .style = .{ .display = .block, .padding = .{ .top = .{ .px = 5 }, .bottom = .{ .px = 5 } } },
        .ground = @fromBackingInt(@intCast(1)),
        .parent = 0,
        .end = 3,
    });
    try b.page.containers.append(testing.allocator, .{ .style = .{ .display = .block }, .ground = @fromBackingInt(@intCast(2)), .parent = 1, .end = 3 });
    builder.owner = 2;
    try builder.boundary(.{});
    try builder.words("aa");
    try builder.finish();
    b.layout = try build(testing.allocator, &b.page, 200, eighteen, Fixed{});

    const fills = b.layout.fills.items;
    try testing.expectEqual(@as(usize, 2), fills.len);
    try testing.expectEqual(@as(page_mod.Swatch, @fromBackingInt(@intCast(1))), fills[0].ground);
    try testing.expectEqual(@as(page_mod.Swatch, @fromBackingInt(@intCast(2))), fills[1].ground);
    try testing.expectEqual(@as(i32, 5 + 18 + 5), fills[0].area.h);
    try testing.expectEqual(@as(i32, 5), fills[1].area.y);
    try testing.expectEqual(@as(i32, 18), fills[1].area.h);
}

test "a box draws its lines inside its edge, its words inside them, and its ground between them" {
    var b = try flexed(200, .{ .display = .block }, &.{
        .{ .words = "aa", .style = .{
            .display = .block,
            .border = .{ .left = .{ .width = .{ .px = 10 }, .colour = .hex(0xf28500) }, .top = .{ .width = .{ .px = 1 } } },
            .padding = .{ .left = .{ .px = 12 } },
        } },
    });
    defer b.deinit();
    // Ten of line and twelve of room before the words; one of line above.
    try testing.expectEqual(@as(i32, 22), b.line(0)[0].x);
    try testing.expectEqual(@as(i32, 1), b.layout.lines.items[0].y);
    try testing.expectEqual(@as(usize, 1), b.layout.fills.items.len);
    const fill = b.layout.fills.items[0];
    try testing.expect(fill.lined());
    try testing.expectEqual(@as(i32, 10), fill.edges.left.width);
    try testing.expectEqual(@as(?rgb.Colour, .hex(0xf28500)), fill.edges.left.colour);
    try testing.expectEqual(@as(i32, 1), fill.edges.top.width);
    try testing.expectEqual(@as(?rgb.Colour, null), fill.edges.top.colour);
    try testing.expectEqual(@as(i32, 0), fill.edges.right.width);
    try testing.expectEqual(@as(i32, 1 + 18), fill.area.h);
    try testing.expectEqual(@as(i32, 200), fill.area.w);
}

test "a box set among a row's items takes its ground with it to where the item goes" {
    var b = try flexed(200, .{ .display = .flex, .justify = .end }, &.{
        .{ .words = "aa", .ground = @fromBackingInt(@intCast(1)), .style = .{ .padding = .{ .right = .{ .px = 8 } } } },
    });
    defer b.deinit();
    const fill = b.layout.fills.items[0];
    // Twelve pixels of words and eight of padding, set at the row's end.
    try testing.expectEqual(@as(i32, 180), fill.area.x);
    try testing.expectEqual(@as(i32, 180), b.line(0)[0].x);
}

test "a box set inline among words keeps no room and paints no ground" {
    var b = try flexed(200, .{ .display = .block }, &.{
        .{ .words = "aa", .ground = @fromBackingInt(@intCast(1)), .style = .{ .display = .@"inline", .padding = .{ .top = .{ .px = 10 } } } },
    });
    defer b.deinit();
    try testing.expectEqual(@as(usize, 0), b.layout.fills.items.len);
    try testing.expectEqual(@as(i32, 0), b.layout.lines.items[0].y);
}

test "a share on a box's side is a share of the room around the box" {
    var b = try flexed(200, .{ .display = .block }, &.{
        .{ .words = "aa", .style = .{ .display = .block, .padding = .{ .left = .{ .percent = 10 } } } },
    });
    defer b.deinit();
    // Ten per cent of the two hundred the box has is twenty.
    try testing.expectEqual(@as(i32, 20), b.line(0)[0].x);
}

test "a page whose boxes ask for no box layout keeps the column it had" {
    var held = try flexed(60, .{ .display = .block }, &.{.{ .words = "aaaa bbbb cccc" }});
    defer held.deinit();
    var plain = try paragraph("aaaa bbbb cccc", 60);
    defer plain.deinit();
    try testing.expectEqual(plain.layout.lines.items.len, held.layout.lines.items.len);
    for (plain.layout.lines.items, held.layout.lines.items) |want, got| {
        try testing.expectEqual(want.y, got.y);
        try testing.expectEqual(want.height, got.height);
    }
    try testing.expectEqual(@as(i32, 0), held.line(0)[0].x);
    try testing.expectEqual(@as(usize, 0), held.layout.placed.items.len);
}

test "a link's words are their own fragment beside the text around them" {
    var b = Built{};
    defer b.deinit();
    var builder = page_mod.Builder{ .gpa = testing.allocator, .page = &b.page };
    try builder.words("see ");
    builder.link = try builder.addLink("https://a.org/", .elsewhere);
    builder.look.ink = .link;
    try builder.words("here");
    builder.link = null;
    builder.look.ink = .text;
    try builder.words(" now");
    try builder.finish();
    b.layout = try build(testing.allocator, &b.page, 600, eighteen, Fixed{});

    const frags = b.line(0);
    try testing.expectEqual(@as(usize, 3), frags.len);
    try testing.expectEqualStrings("here", b.fragText(frags[1]));
    try testing.expectEqual(@as(i32, 24), frags[1].x);
    try testing.expectEqual(@as(i32, 24), frags[1].width);
}

test "a row that wraps begins another below its tallest item, with the gap between the rows" {
    // Four boxes of thirty pixels in a row of a hundred, ten apart: two fit
    // a row, and the second item's words take two lines.
    var b = try flexed(100, .{ .display = .flex, .wrap = true, .gap = .{ .px = 10 } }, &.{
        .{ .words = "aaaaa", .style = .{ .width = .{ .px = 30 } } },
        .{ .words = "bbbb bbbb", .style = .{ .width = .{ .px = 30 } } },
        .{ .words = "cc", .style = .{ .width = .{ .px = 30 } } },
        .{ .words = "dd", .style = .{ .width = .{ .px = 30 } } },
    });
    defer b.deinit();
    const placed = b.layout.placed.items;
    try testing.expectEqual(@as(usize, 4), placed.len);
    try testing.expectEqual(@as(i32, 0), placed[0].area.x);
    try testing.expectEqual(@as(i32, 40), placed[1].area.x);
    try testing.expectEqual(@as(i32, 0), placed[1].area.y);
    try testing.expectEqual(@as(i32, 0), placed[2].area.x);
    try testing.expectEqual(@as(i32, 46), placed[2].area.y);
    try testing.expectEqual(@as(i32, 40), placed[3].area.x);
    try testing.expectEqual(@as(i32, 46), placed[3].area.y);
    // Every item of a row is drawn as tall as the row, and its words go
    // with it.
    try testing.expectEqual(@as(i32, 36), placed[0].area.h);
    try testing.expectEqual(@as(i32, 18), placed[2].area.h);
    try testing.expectEqual(@as(i32, 46), b.layout.lines.items[3].y);
    try testing.expectEqual(@as(i32, 36 + 10 + 18), b.layout.height);
}

test "items that grow take the room a row leaves over, in proportion" {
    var b = try flexed(300, flex, &.{
        .{ .words = "aa", .style = .{ .grow = 1, .basis = .{ .px = 0 } } },
        .{ .words = "bb", .style = .{ .grow = 2, .basis = .{ .px = 0 } } },
    });
    defer b.deinit();
    const placed = b.layout.placed.items;
    try testing.expectEqual(@as(i32, 100), placed[0].area.w);
    try testing.expectEqual(@as(i32, 100), placed[1].area.x);
    try testing.expectEqual(@as(i32, 200), placed[1].area.w);
    // One that grows beside one that does not: the room past the other's
    // words is all its own.
    var one = try flexed(300, flex, &.{
        .{ .words = "aa" },
        .{ .words = "bb", .style = .{ .grow = 1 } },
    });
    defer one.deinit();
    try testing.expectEqual(@as(i32, 12), one.layout.placed.items[0].area.w);
    try testing.expectEqual(@as(i32, 288), one.layout.placed.items[1].area.w);
}

test "an item that does not shrink keeps what it starts from, and one that does gives up room, but not past its widest word" {
    var b = try flexed(100, flex, &.{
        .{ .words = "aa", .style = .{ .basis = .{ .px = 60 }, .shrink = 0 } },
        .{ .words = "bb", .style = .{ .width = .{ .px = 60 } } },
    });
    defer b.deinit();
    const placed = b.layout.placed.items;
    try testing.expectEqual(@as(i32, 60), placed[0].area.w);
    try testing.expectEqual(@as(i32, 60), placed[1].area.x);
    try testing.expectEqual(@as(i32, 40), placed[1].area.w);
    // Two words of twelve letters in a row of sixty: neither gives up the
    // width of its word, so the second stands past the row's end.
    var held = try flexed(60, flex, &.{ .{ .words = "aaaaaaaaaaaa" }, .{ .words = "bbbbbbbbbbbb" } });
    defer held.deinit();
    try testing.expectEqual(@as(i32, 60), held.layout.placed.items[0].area.w);
    try testing.expectEqual(@as(i32, 60), held.layout.placed.items[1].area.x);
}

test "an item that says no width is as wide as its words would come to on one line, and no wider than the row" {
    // Words in a row of two hundred: the second wraps rather than being
    // squeezed, and is laid out at the width it ends with.
    var b = try flexed(200, .{ .display = .flex, .wrap = true }, &.{
        .{ .words = "aa" },
        .{ .words = "bbbb bbbb bbbb bbbb bbbb bbbb bbbb bbbb bbbb bbbb bbbb bbbb bbbb bbbb bbbb bbbb bbbb bbbb bbbb bbbb" },
    });
    defer b.deinit();
    const placed = b.layout.placed.items;
    try testing.expectEqual(@as(i32, 12), placed[0].area.w);
    try testing.expectEqual(@as(i32, 0), placed[1].area.x);
    try testing.expectEqual(@as(i32, 18), placed[1].area.y);
    try testing.expectEqual(@as(i32, 200), placed[1].area.w);
    // Six words of five letters a line, at most.
    try testing.expectEqual(@as(i32, 18 * 4), placed[1].area.h);
    for (b.layout.lines.items[1..]) |line| {
        for (b.layout.fragsOf(line)) |frag| try testing.expect(frag.x + frag.width <= 200);
    }
}

test "a grid sets its items in the columns it names, a row as tall as its tallest cell" {
    var columns = page_mod.Tracks{};
    try columns.named.append(.{ .share = 1 });
    try columns.named.append(.{ .share = 1 });
    try columns.named.append(.{ .share = 1 });
    var b = try flexed(320, .{ .display = .grid, .columns = columns, .gap = .{ .px = 10 } }, &.{
        .{ .words = "aa" }, .{ .words = "bbbb bbbb bbbb bbbb" }, .{ .words = "cc" }, .{ .words = "dd" },
    });
    defer b.deinit();
    const placed = b.layout.placed.items;
    try testing.expectEqual(@as(usize, 4), placed.len);
    for (placed[0..3], [_]i32{ 0, 110, 220 }) |item, x| {
        try testing.expectEqual(x, item.area.x);
        try testing.expectEqual(@as(i32, 100), item.area.w);
        try testing.expectEqual(@as(i32, 0), item.area.y);
        try testing.expectEqual(@as(i32, 36), item.area.h);
    }
    try testing.expectEqual(@as(i32, 0), placed[3].area.x);
    try testing.expectEqual(@as(i32, 46), placed[3].area.y);
    try testing.expectEqual(@as(i32, 64), b.layout.height);
}

test "a grid's columns are as long as they say, the shares dividing the rest, and a cell spans the columns it says" {
    var columns = page_mod.Tracks{};
    try columns.named.append(.{ .length = .{ .px = 160 } });
    try columns.named.append(.{ .share = 1 });
    var b = try flexed(400, .{ .display = .grid, .columns = columns, .gap = .{ .px = 16 } }, &.{
        .{ .words = "nav" },
        .{ .words = "main" },
        .{ .words = "foot", .style = .{ .span = 2 } },
    });
    defer b.deinit();
    const placed = b.layout.placed.items;
    try testing.expectEqual(@as(i32, 160), placed[0].area.w);
    try testing.expectEqual(@as(i32, 176), placed[1].area.x);
    try testing.expectEqual(@as(i32, 224), placed[1].area.w);
    try testing.expectEqual(@as(i32, 0), placed[2].area.x);
    try testing.expectEqual(@as(i32, 34), placed[2].area.y);
    try testing.expectEqual(@as(i32, 400), placed[2].area.w);

    // As many columns as fit of one width: three of a hundred and fifty,
    // fifteen apart, in four hundred and eighty.
    var fit = try flexed(480, .{ .display = .grid, .columns = .{ .fit = .{ .px = 150 } }, .gap = .{ .px = 15 } }, &.{
        .{ .words = "aa" }, .{ .words = "bb" }, .{ .words = "cc" }, .{ .words = "dd" },
    });
    defer fit.deinit();
    try testing.expectEqual(@as(i32, 150), fit.layout.placed.items[0].area.w);
    try testing.expectEqual(@as(i32, 330), fit.layout.placed.items[2].area.x);
    try testing.expectEqual(@as(i32, 33), fit.layout.placed.items[3].area.y);
}

test "an item without a height of its own is drawn as tall as its row, ground and all, unless the row says otherwise" {
    var b = try flexed(200, flex, &.{
        .{ .words = "aa", .ground = @fromBackingInt(@intCast(1)) },
        .{ .words = "bbbb bbbb", .style = .{ .width = .{ .px = 30 } } },
    });
    defer b.deinit();
    try testing.expectEqual(@as(i32, 36), b.layout.placed.items[0].area.h);
    try testing.expectEqual(@as(i32, 36), b.layout.fills.items[0].area.h);
    // Set at the start of the row instead, it is as tall as its words.
    var topped = try flexed(200, .{ .display = .flex, .items = .start }, &.{
        .{ .words = "aa", .ground = @fromBackingInt(@intCast(1)) },
        .{ .words = "bbbb bbbb", .style = .{ .width = .{ .px = 30 }, .self_align = .end } },
    });
    defer topped.deinit();
    try testing.expectEqual(@as(i32, 18), topped.layout.placed.items[0].area.h);
    try testing.expectEqual(@as(i32, 18), topped.layout.fills.items[0].area.h);
    try testing.expectEqual(@as(i32, 0), topped.layout.placed.items[1].area.y);
}

test "an em is sixteen pixels" {
    var b = try flexed(200, .{ .display = .flex, .gap = .{ .em = 1 } }, &.{ .{ .words = "aa" }, .{ .words = "bb" } });
    defer b.deinit();
    try testing.expectEqual(@as(i32, 28), b.layout.placed.items[1].area.x);
}

test "a box out of the flow is set where it is and takes no room, in a column and in a row" {
    var column = try flexed(200, .{ .display = .block }, &.{
        .{ .words = "aa", .style = .{ .display = .block, .position = .absolute } },
        .{ .words = "bb", .style = .{ .display = .block } },
    });
    defer column.deinit();
    // Both words begin at the top: the lifted one, and the one after it,
    // which goes where it would have gone without it.
    try testing.expectEqual(@as(usize, 2), column.layout.lines.items.len);
    try testing.expectEqual(@as(i32, 0), column.layout.lines.items[0].y);
    try testing.expectEqual(@as(i32, 0), column.layout.lines.items[1].y);
    try testing.expectEqual(@as(i32, 18), column.layout.height);

    var row = try flexed(200, flex, &.{
        .{ .words = "aa" },
        .{ .words = "cc", .style = .{ .position = .absolute } },
        .{ .words = "bb" },
    });
    defer row.deinit();
    // The lifted box is no item of the row: the two others stand side by
    // side as if it were not there, and it is set over the row's start.
    const placed = row.layout.placed.items;
    try testing.expectEqual(@as(usize, 2), placed.len);
    try testing.expectEqual(@as(i32, 12), placed[1].area.x);
    try testing.expectEqual(@as(i32, 18), row.layout.height);
    var lifted = false;
    for (row.layout.lines.items) |line| {
        const frags = row.layout.fragsOf(line);
        if (frags.len > 0 and std.mem.eql(u8, row.fragText(frags[0]), "cc")) lifted = line.y == 0 and frags[0].x == 0;
    }
    try testing.expect(lifted);
}

/// Where `word` was drawn, which once a box has been lifted is no longer
/// told by which line came first.
fn expectWordAt(b: *Built, word: []const u8, x: i32, y: i32) !void {
    for (b.layout.lines.items) |line| {
        const frags = b.layout.fragsOf(line);
        if (frags.len == 0 or !std.mem.eql(u8, b.fragText(frags[0]), word)) continue;
        try testing.expectEqual(x, frags[0].x);
        try testing.expectEqual(y, line.y);
        return;
    }
    return error.NotDrawn;
}

test "a positioned box goes where its sides say, against the box it is positioned from" {
    // The box they are positioned from is two hundred wide and a hundred
    // tall, and says so.
    const from = page_mod.BoxStyle{ .display = .block, .position = .relative, .height = .{ .px = 100 } };
    var b = try flexed(200, from, &.{
        .{ .words = "aa", .style = .{
            .display = .block,
            .position = .absolute,
            .width = .{ .px = 60 },
            .inset = .{ .top = .{ .px = 20 }, .left = .{ .px = 30 } },
        } },
        .{ .words = "bb", .style = .{ .display = .block } },
    });
    defer b.deinit();
    try expectWordAt(&b, "aa", 30, 20);
    // The box after it goes where it would have gone without it.
    try expectWordAt(&b, "bb", 0, 0);
    try testing.expectEqual(@as(i32, 100), b.layout.height);

    // The far sides are measured back from the far sides of that box, and a
    // share is a share of it: a fifth down and a quarter across.
    var far = try flexed(200, from, &.{
        .{ .words = "aa", .style = .{
            .display = .block,
            .position = .absolute,
            .width = .{ .px = 60 },
            .inset = .{ .bottom = .{ .px = 10 }, .right = .{ .px = 20 } },
        } },
        .{ .words = "bb", .style = .{
            .display = .block,
            .position = .absolute,
            .width = .{ .px = 60 },
            .inset = .{ .top = .{ .percent = 20 }, .left = .{ .percent = 25 } },
        } },
    });
    defer far.deinit();
    try expectWordAt(&far, "aa", 120, 72);
    try expectWordAt(&far, "bb", 50, 20);
}

test "a positioned box is set against the nearest box above it that positions" {
    // Two cards of a hundred pixels, each with its words set against its own
    // foot, which is what a card with a picture and a headline over it is.
    var b = Built{};
    defer b.deinit();
    const gpa = testing.allocator;
    const card = page_mod.BoxStyle{ .display = .block, .position = .relative, .height = .{ .px = 100 } };
    const over = page_mod.BoxStyle{ .display = .block, .position = .absolute, .inset = .{ .bottom = .{ .px = 0 } } };
    try b.page.containers.append(gpa, .{ .style = .{ .display = .block }, .end = 5 });
    try b.page.containers.append(gpa, .{ .style = card, .parent = 0, .end = 3 });
    try b.page.containers.append(gpa, .{ .style = over, .parent = 1, .end = 3 });
    try b.page.containers.append(gpa, .{ .style = card, .parent = 0, .end = 5 });
    try b.page.containers.append(gpa, .{ .style = over, .parent = 3, .end = 5 });
    var builder = page_mod.Builder{ .gpa = gpa, .page = &b.page };
    for ([_]u32{ 2, 4 }, [_][]const u8{ "aa", "bb" }) |owner, words| {
        builder.owner = owner;
        try builder.boundary(.{});
        try builder.words(words);
    }
    try builder.finish();
    b.layout = try build(gpa, &b.page, 200, eighteen, Fixed{});

    // Each headline sits at the foot of its own card, not of the page.
    try expectWordAt(&b, "aa", 0, 82);
    try expectWordAt(&b, "bb", 0, 182);
    try testing.expectEqual(@as(i32, 200), b.layout.height);
}

test "a positioned box that names both its sides is as wide and as tall as they leave" {
    const from = page_mod.BoxStyle{ .display = .block, .position = .relative, .height = .{ .px = 100 } };
    var b = try flexed(200, from, &.{
        .{ .words = "aa", .ground = @fromBackingInt(@intCast(1)), .style = .{
            .display = .block,
            .position = .absolute,
            .inset = .{ .top = .{ .px = 10 }, .bottom = .{ .px = 20 }, .left = .{ .px = 30 }, .right = .{ .px = 40 } },
        } },
    });
    defer b.deinit();
    try expectWordAt(&b, "aa", 30, 10);
    // Two hundred less thirty and forty across, a hundred less ten and
    // twenty down: the box itself, and what stands below it.
    try testing.expectEqual(@as(usize, 1), b.layout.fills.items.len);
    const fill = b.layout.fills.items[0].area;
    try testing.expectEqual(@as(i32, 130), fill.w);
    try testing.expectEqual(@as(i32, 70), fill.h);
    try testing.expectEqual(@as(i32, 100), b.layout.height);
}

test "a box the page moves from where the flow put it keeps the room it had" {
    const held = [_]Held{
        .{ .words = "aa", .style = .{ .display = .block, .position = .relative, .inset = .{ .top = .{ .px = 5 }, .left = .{ .px = 7 } } } },
        .{ .words = "bb", .style = .{ .display = .block } },
    };
    var moved = try flexed(200, .{ .display = .block }, &held);
    defer moved.deinit();
    var still = try flexed(200, .{ .display = .block }, &.{
        .{ .words = "aa", .style = .{ .display = .block } },
        .{ .words = "bb", .style = .{ .display = .block } },
    });
    defer still.deinit();
    // It is drawn where the page moved it to.
    try testing.expectEqual(still.layout.lines.items[0].y + 5, moved.layout.lines.items[0].y);
    try testing.expectEqual(still.line(0)[0].x + 7, moved.line(0)[0].x);
    // What follows it, and how tall the page is, are as they were.
    try testing.expectEqual(still.layout.lines.items[1].y, moved.layout.lines.items[1].y);
    try testing.expectEqual(still.line(1)[0].x, moved.line(1)[0].x);
    try testing.expectEqual(still.layout.height, moved.layout.height);
}

test "a length in rem is a share of the page's own text size" {
    var b = try flexed(400, flex, &.{
        .{ .words = "aa", .style = .{ .width = .{ .rem = 10 } } },
        .{ .words = "bb", .style = .{ .width = .{ .em = 10 } } },
    });
    defer b.deinit();
    // With no size of its own, a page is measured in the size the browser's
    // text starts at, which is what an em is measured in either way.
    try testing.expectEqual(@as(i32, 160), b.layout.placed.items[0].area.w);
    try testing.expectEqual(@as(i32, 160), b.layout.placed.items[1].area.w);

    var own = try flexed(400, flex, &.{
        .{ .words = "aa", .style = .{ .width = .{ .rem = 10 } } },
        .{ .words = "bb", .style = .{ .width = .{ .em = 10 } } },
    });
    defer own.deinit();
    own.page.root_text = 10;
    own.layout.deinit(testing.allocator);
    own.layout = try build(testing.allocator, &own.page, 400, eighteen, Fixed{});
    try testing.expectEqual(@as(i32, 100), own.layout.placed.items[0].area.w);
    try testing.expectEqual(@as(i32, 160), own.layout.placed.items[1].area.w);
}

test "a height that is a share of a height not known is no height at all" {
    // A box a hundred per cent tall in a row is as tall as its words, as it
    // is in a browser; one a share of the window's height is that share.
    var b = try flexed(200, flex, &.{
        .{ .words = "aa", .style = .{ .height = .{ .percent = 100 } } },
        .{ .words = "bb", .style = .{ .height = .{ .vh = 50 } } },
    });
    defer b.deinit();
    try testing.expectEqual(@as(i32, 100), b.layout.placed.items[1].area.h);
    try testing.expectEqual(@as(i32, 100), b.layout.placed.items[0].area.h);
    try testing.expectEqual(@as(i32, 100), b.layout.height);
    var alone = try flexed(200, flex, &.{.{ .words = "aa", .style = .{ .height = .{ .percent = 100 } } }});
    defer alone.deinit();
    try testing.expectEqual(@as(i32, 18), alone.layout.height);
}

test "a box is as tall as it says, and what spills past that is cut off where it clips" {
    // A box a hundred tall with one line of words leaves the next block
    // below the hundred.
    var tall = try flexed(200, .{ .display = .block }, &.{
        .{ .words = "aa", .style = .{ .display = .block, .height = .{ .px = 100 } } },
        .{ .words = "bb", .style = .{ .display = .block } },
    });
    defer tall.deinit();
    try testing.expect(tall.layout.lines.items[1].y >= 100);

    // Three lines of words in a box twenty tall that clips: one line stays,
    // and the next block follows the twenty.
    var cut = try flexed(44, .{ .display = .block }, &.{
        .{ .words = "aaaa bbbb cccc", .style = .{ .display = .block, .height = .{ .px = 20 }, .clips = true } },
        .{ .words = "dd", .style = .{ .display = .block } },
    });
    defer cut.deinit();
    var kept: usize = 0;
    for (cut.layout.lines.items[0..3]) |line| {
        if (line.count > 0) kept += 1;
    }
    try testing.expectEqual(@as(usize, 1), kept);
    try testing.expect(cut.layout.lines.items[3].y >= 20 and cut.layout.lines.items[3].y < 54);

    // The same box that does not clip keeps every line, and the next block
    // follows them.
    var open = try flexed(44, .{ .display = .block }, &.{
        .{ .words = "aaaa bbbb cccc", .style = .{ .display = .block, .height = .{ .px = 20 } } },
        .{ .words = "dd", .style = .{ .display = .block } },
    });
    defer open.deinit();
    for (open.layout.lines.items[0..3]) |line| try testing.expect(line.count > 0);
    try testing.expect(open.layout.lines.items[3].y >= 54);
}

test "boxes that float are set as a row, the ones floating right at its end, and the words after them go beside them" {
    var left = try flexed(200, .{ .display = .block }, &.{
        .{ .words = "aa", .style = .{ .display = .block, .float = .left, .width = .{ .px = 50 } } },
        .{ .words = "bb", .style = .{ .display = .block, .float = .left, .width = .{ .px = 50 } } },
        .{ .words = "cc", .style = .{ .display = .block, .float = .left, .width = .{ .px = 50 } } },
        .{ .words = "dd", .style = .{ .display = .block } },
    });
    defer left.deinit();
    const placed = left.layout.placed.items;
    try testing.expectEqual(@as(usize, 3), placed.len);
    for (placed, [_]i32{ 0, 50, 100 }) |item, x| {
        try testing.expectEqual(x, item.area.x);
        try testing.expectEqual(@as(i32, 0), item.area.y);
    }
    // The words after the floats stand beside them, in the room they leave.
    const beside = left.layout.lines.items[3];
    try testing.expectEqual(@as(i32, 0), beside.y);
    try testing.expectEqual(@as(i32, 150), left.layout.fragsOf(beside)[0].x);

    var right = try flexed(200, .{ .display = .block }, &.{
        .{ .words = "aa", .style = .{ .display = .block, .float = .right, .width = .{ .px = 50 } } },
        .{ .words = "bb", .style = .{ .display = .block, .float = .right, .width = .{ .px = 50 } } },
        .{ .words = "dd", .style = .{ .display = .block } },
    });
    defer right.deinit();
    try testing.expectEqual(@as(i32, 100), right.layout.placed.items[0].area.x);
    try testing.expectEqual(@as(i32, 150), right.layout.placed.items[1].area.x);
    try testing.expectEqual(@as(i32, 0), right.layout.fragsOf(right.layout.lines.items[2])[0].x);

    // Words left less than a quarter of their room beside a float go below
    // it, and the box holding the float reaches as far as the float does.
    var crowded = try flexed(200, .{ .display = .block }, &.{
        .{ .words = "aa bb cc dd ee", .style = .{ .display = .block, .float = .left, .width = .{ .px = 170 } } },
        .{ .words = "ff", .style = .{ .display = .block } },
    });
    defer crowded.deinit();
    const under = crowded.layout.lines.items[crowded.layout.lines.items.len - 1];
    try testing.expectEqual(@as(i32, 0), crowded.layout.fragsOf(under)[0].x);
    try testing.expect(under.y >= 18);
    try testing.expect(crowded.layout.height >= under.y + 18);
}

test "an item holding a wide picture the page lets shrink shrinks with its row" {
    var b = Built{};
    defer b.deinit();
    var builder = page_mod.Builder{ .gpa = testing.allocator, .page = &b.page };
    try b.page.containers.append(testing.allocator, .{ .style = flex });
    try b.page.containers.append(testing.allocator, .{ .style = .{}, .parent = 0, .end = 2 });
    try b.page.containers.append(testing.allocator, .{ .style = .{}, .parent = 0, .end = 3 });
    b.page.containers.items[0].end = 3;
    builder.owner = 1;
    try builder.boundary(.{});
    try builder.addPicture("https://a.org/wide.png", "", 700, 350, true);
    builder.owner = 2;
    try builder.boundary(.{});
    try builder.words("aside words");
    try builder.finish();
    b.layout = try build(testing.allocator, &b.page, 400, eighteen, Fixed{});
    const placed = b.layout.placed.items;
    try testing.expectEqual(@as(usize, 2), placed.len);
    try testing.expect(placed[0].area.w + placed[1].area.w <= 400);
    try testing.expect(placed[1].area.x + placed[1].area.w <= 400);
}

test "a least width or height holds what a box comes to, and gives it no size of its own" {
    // A grid that may be no narrower than nought is as wide as its room,
    // and its columns share that.
    var columns = page_mod.Tracks{};
    try columns.named.append(.{ .share = 1 });
    try columns.named.append(.{ .share = 1 });
    var grid = try flexed(300, .{ .display = .grid, .columns = columns, .min_width = .{ .px = 0 } }, &.{
        .{ .words = "aa", .style = .{ .min_width = .{ .px = 0 } } },
        .{ .words = "bb", .style = .{ .min_height = .{ .px = 0 } } },
    });
    defer grid.deinit();
    try testing.expectEqual(@as(i32, 150), grid.layout.placed.items[0].area.w);
    try testing.expectEqual(@as(i32, 150), grid.layout.placed.items[1].area.x);
    // An item that may be no shorter than forty is forty tall with one line
    // of words, and one that may be no narrower than a hundred is a hundred
    // wide with two letters.
    var row = try flexed(300, flex, &.{
        .{ .words = "aa", .style = .{ .min_height = .{ .px = 40 } } },
        .{ .words = "bb", .style = .{ .min_width = .{ .px = 100 } } },
    });
    defer row.deinit();
    try testing.expectEqual(@as(i32, 40), row.layout.placed.items[0].area.h);
    try testing.expectEqual(@as(i32, 100), row.layout.placed.items[1].area.w);
}
