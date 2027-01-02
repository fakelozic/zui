//! Layout: sizes and places a tree of boxes from one call of the app's view, without calling the
//! view again (docs/archive/research-2026-12-09-widget-core.md §1 and §10).
//!
//! The tree is a preorder slice of `Node`s. Each node's `end` is one past its last descendant, so
//! its first child is the next node and each child's `end` is the next sibling. `Tree` builds one.
//! A node without children is a leaf whose size comes from its `content`.
//!
//! The steps of one frame, in order:
//!
//! 1. `widths`: check the tree, measure widths bottom-up, assign them top-down.
//! 2. The caller wraps text (or sizes images) at `innerWidth(i)` and reports the height with
//!    `measured`. Leaves it skips keep `content.h`.
//! 3. `place`: measure heights bottom-up, assign them top-down, then place every box from absolute
//!    logical edges, with its clip, content extent and first baseline.
//!
//! `solve` does 1 and 3 for a tree with nothing to wrap.
//!
//! **Sizes.** Each axis has a `Size`: `fit` (its content), `grow` (its content, then a share of
//! the space left over), `fixed` (exact) or `percent` (a fraction of the parent's inner span), each
//! clamped to `min`..`max`. Along a row's width or a column's height, leftover space raises the
//! smallest `grow` children together towards the next one, freezing each at its `max`: 20 and 80
//! with 40 left over become 60 and 80, or 40 and 100 when the first stops at 40. A shortage
//! lowers the largest `fit` and `grow` children together, never below their floor (their `min`, or
//! what their content cannot lose, such as the widest word). What remains overflows. `fixed` and
//! `percent` never change to fit. Across the axis, and on both axes in a stack, `grow` takes the
//! parent's inner span and `fit` its content capped by that span, never below the floor.
//!
//! **Percentages** resolve against the parent's inner span less its gaps. While the parent's size
//! is still being found from its content, a percentage child adds only its `min`. Along a scrolling
//! axis the span is unbounded, so a percentage acts as `fit`.
//!
//! **Overflow.** Children may overflow a `visible` axis. `clip` cuts their paint and input to the
//! node's box and lets the node be smaller than its content. `scroll` also lays the content out
//! unbounded on that axis (no shrinking), keeps `Box.rect` as the viewport and `Box.content` as the
//! moved content: the scroll range is `content.w - rect.w`. The root is clipped to the area.
//!
//! **Storage.** A `Layout` keeps three arrays sized to the largest tree it has seen: per node 64
//! bytes of work, a 56-byte `Box` and 8 bytes of distribution breakpoints (`retained()` reports
//! the total with growth headroom, about 190 bytes a node). A steady frame allocates nothing. A
//! failed call leaves `boxes()` as the last successful `place` made it.
//!
//! **Cost.** Every pass is linear except distribution, which sorts each row's or column's
//! breakpoints: O(n log n) in its children. No recursion, so depth costs no stack.
//!
//! Coordinates stay in logical pixels: snap shared edges once at output.

const std = @import("std");

const inf = std.math.inf(f32);
const X = 0;
const Y = 1;
const Axis = u1;

/// A rectangle in logical pixels. Same fields as `draw.Rect`.
pub const Rect = struct {
    x: f32 = 0,
    y: f32 = 0,
    w: f32 = 0,
    h: f32 = 0,

    /// Nothing inside it can be seen or hit.
    pub fn isEmpty(r: Rect) bool {
        return !(r.w > 0 and r.h > 0);
    }

    fn start(r: Rect, a: Axis) f32 {
        return if (a == X) r.x else r.y;
    }

    fn len(r: Rect, a: Axis) f32 {
        return if (a == X) r.w else r.h;
    }

    /// `r` with its span on axis `a` cut to `by`'s (zero long, at the nearest edge, if apart).
    fn cut(r: Rect, by: Rect, a: Axis) Rect {
        const lo = @max(r.start(a), by.start(a));
        const hi = @max(@min(r.start(a) + r.len(a), by.start(a) + by.len(a)), lo);
        var o = r;
        if (a == X) {
            o.x = lo;
            o.w = hi - lo;
        } else {
            o.y = lo;
            o.h = hi - lo;
        }
        return o;
    }
};

/// How one axis of a node is sized.
pub const Rule = union(enum) {
    /// Its content (padding included).
    fit,
    /// Its content, then a share of what its parent has left.
    grow,
    /// Exactly this many logical pixels.
    fixed: f32,
    /// This fraction (0 to 1) of the parent's inner span.
    percent: f32,
};

/// A rule with its clamps. Every result stays within `min`..`max`.
pub const Size = struct {
    rule: Rule = .fit,
    min: f32 = 0,
    max: f32 = inf,

    /// Its content.
    pub const fit: Size = .{};
    /// Its content, then a share of the space left over.
    pub const grow: Size = .{ .rule = .grow };

    /// Exactly `v` logical pixels. Less than none is none: what is left of a window after the margins can be less than that, in a very small one.
    pub fn fixed(v: f32) Size {
        return .{ .rule = .{ .fixed = if (v < 0) 0 else v } };
    }

    /// `fraction` (0 to 1) of the parent's inner span.
    pub fn percent(fraction: f32) Size {
        return .{ .rule = .{ .percent = fraction } };
    }

    fn clamp(s: Size, v: f32) f32 {
        return @min(@max(v, s.min), s.max);
    }
};

/// Space inside a node's edges.
pub const Pad = struct {
    left: f32 = 0,
    top: f32 = 0,
    right: f32 = 0,
    bottom: f32 = 0,

    /// `v` on every side.
    pub fn all(v: f32) Pad {
        return .{ .left = v, .top = v, .right = v, .bottom = v };
    }

    /// `x` left and right, `y` top and bottom.
    pub fn xy(x: f32, y: f32) Pad {
        return .{ .left = x, .top = y, .right = x, .bottom = y };
    }

    fn start(p: Pad, a: Axis) f32 {
        return if (a == X) p.left else p.top;
    }

    fn sum(p: Pad, a: Axis) f32 {
        return if (a == X) p.left + p.right else p.top + p.bottom;
    }
};

/// How a node lines up its children.
pub const Dir = enum {
    /// Top to bottom.
    column,
    /// Left to right.
    row,
    /// On top of each other, in build order (the last is painted last).
    stack,
};

/// Where children sit on one axis. Along a row or column it moves the whole group; across it (and
/// in a stack) each child.
pub const Align = enum {
    start,
    center,
    end,
    /// Only for a row's `align_y`: children with a baseline share one line, the group is centred,
    /// and children without one are centred.
    baseline,
};

/// What happens to children larger than a node, per axis.
pub const Overflow = enum { visible, clip, scroll };

/// What a leaf measures, logical pixels.
pub const Content = struct {
    /// Preferred width: unwrapped text, an image's natural width.
    w: f32 = 0,
    /// The narrowest it can go (the widest word); `null` means `w`.
    min_w: ?f32 = null,
    /// Height. For wrapped text, report the height at the assigned width with `Layout.measured`.
    h: f32 = 0,
    /// The shortest it can go; `null` means `h`.
    min_h: ?f32 = null,
    /// First baseline, from the top of the content (inside the padding).
    baseline: ?f32 = null,
};

/// One box of the tree.
pub const Node = struct {
    /// One past its last descendant (`Tree` fills it in).
    end: u32 = 0,
    dir: Dir = .column,
    w: Size = .{},
    h: Size = .{},
    pad: Pad = .{},
    /// Space between neighbouring children along a row or column.
    gap: f32 = 0,
    align_x: Align = .start,
    align_y: Align = .start,
    overflow_x: Overflow = .visible,
    overflow_y: Overflow = .visible,
    /// How far the content is scrolled on a `scroll` axis (clamped to its range).
    scroll_x: f32 = 0,
    scroll_y: f32 = 0,
    /// A leaf's measurements. Ignored for a node with children.
    content: Content = .{},

    fn size(n: Node, a: Axis) Size {
        return if (a == X) n.w else n.h;
    }

    fn overflow(n: Node, a: Axis) Overflow {
        return if (a == X) n.overflow_x else n.overflow_y;
    }

    fn alignment(n: Node, a: Axis) Align {
        return if (a == X) n.align_x else n.align_y;
    }

    fn scroll(n: Node, a: Axis) f32 {
        return if (a == X) n.scroll_x else n.scroll_y;
    }

    /// The axis children follow each other on, or null for a stack.
    fn main(n: Node) ?Axis {
        return switch (n.dir) {
            .row => X,
            .column => Y,
            .stack => null,
        };
    }
};

/// Where a node ended up, logical pixels.
pub const Box = struct {
    /// Its box (a scroll node's viewport).
    rect: Rect,
    /// Where it may paint and take input: the area and every clipping ancestor, intersected.
    /// Its own `clip` or `scroll` only cuts its children.
    clip: Rect,
    /// Its padding and children, at least `rect`, moved by its scroll. Larger than `rect` on an
    /// axis means overflow there, or the scroll range on a `scroll` axis.
    content: Rect,
    /// Absolute y of its first baseline. A scroll-y node has none.
    baseline: ?f32,
};

/// Builds a preorder tree: `open` a node, add its children, `close` it.
pub const Tree = struct {
    nodes: std.ArrayList(Node) = .empty,

    /// Frees the nodes.
    pub fn deinit(t: *Tree, gpa: std.mem.Allocator) void {
        t.nodes.deinit(gpa);
    }

    /// Starts a new tree, keeping the storage.
    pub fn clear(t: *Tree) void {
        t.nodes.clearRetainingCapacity();
    }

    /// Adds a node; children added until `close(index)` go inside it.
    pub fn open(t: *Tree, gpa: std.mem.Allocator, n: Node) error{OutOfMemory}!u32 {
        const i: u32 = @intCast(t.nodes.items.len);
        try t.nodes.append(gpa, n);
        return i;
    }

    /// Ends node `i` (from `open`): what was added since are its children.
    pub fn close(t: *Tree, i: u32) void {
        t.nodes.items[i].end = @intCast(t.nodes.items.len);
    }

    /// Adds a node without children.
    pub fn leaf(t: *Tree, gpa: std.mem.Allocator, n: Node) error{OutOfMemory}!u32 {
        const i = try t.open(gpa, n);
        t.close(i);
        return i;
    }
};

/// Why `widths`, `measured` or `place` failed.
pub const Error = error{
    OutOfMemory,
    /// More nodes than `Limits.nodes`.
    TooManyNodes,
    /// Nested deeper than `Limits.depth`.
    TooDeep,
    /// An `end` outside its parent, or a root that does not span the slice. See `Layout.bad`.
    InvalidTree,
    /// A length that is negative, not finite, over `max_length` or out of order, a percentage
    /// outside 0 to 1, or a baseline alignment off a row's `align_y`. See `Layout.bad`.
    InvalidValue,
    /// `measured` or `place` without a `widths` first.
    OutOfOrder,
};

/// The largest length a tree may give (a `max` may be infinite): 2^24 logical pixels, where an
/// f32 still holds every whole pixel. Sums over `Limits.nodes` nodes then stay finite.
pub const max_length: f32 = 1 << 24;

/// Bounds on one tree, checked before any work.
pub const Limits = struct {
    nodes: u32 = 16384,
    depth: u32 = 256,
};

/// Per-node scratch.
const Work = struct {
    parent: u32,
    depth: u32,
    /// Its `fit` size per axis (content plus padding, clamped).
    fit: [2]f32,
    /// The least it can shrink to per axis.
    floor: [2]f32,
    /// The assigned size per axis.
    size: [2]f32,
    /// A leaf's height, shortest height and baseline (from `content` or `measured`).
    leaf_h: f32,
    leaf_min_h: f32,
    leaf_base: ?f32,
    /// First baseline from the top at the preferred height.
    base_fit: ?f32,
    /// First baseline at the minimum height during measurement, then at the assigned height.
    base: ?f32,
};

comptime {
    // The storage note at the top of this file counts on it.
    std.debug.assert(@sizeOf(Work) == 64);
}

/// Lays out trees, keeping its storage between frames.
pub const Layout = struct {
    limits: Limits = .{},
    /// After `InvalidTree`, `InvalidValue` or `TooDeep`: the first node at fault.
    bad: ?u32 = null,
    work: std.ArrayList(Work) = .empty,
    out: std.ArrayList(Box) = .empty,
    /// Breakpoints while distributing: two per node at most.
    levels: std.ArrayList(f32) = .empty,
    nodes: []const Node = &.{},
    area: Rect = .{},
    stage: enum { idle, widths } = .idle,

    /// Frees the working storage.
    pub fn deinit(l: *Layout, gpa: std.mem.Allocator) void {
        l.work.deinit(gpa);
        l.out.deinit(gpa);
        l.levels.deinit(gpa);
        l.* = undefined;
    }

    /// Bytes kept between frames.
    pub fn retained(l: Layout) usize {
        return l.work.capacity * @sizeOf(Work) + l.out.capacity * @sizeOf(Box) +
            l.levels.capacity * @sizeOf(f32);
    }

    /// Steps 1 and 3 together, for a tree whose leaves need no measuring at their width.
    pub fn solve(l: *Layout, gpa: std.mem.Allocator, nodes: []const Node, area: Rect) Error![]const Box {
        try l.widths(gpa, nodes, area);
        try l.place();
        return l.boxes();
    }

    /// Step 1: checks `nodes` and assigns every width. The root is sized inside `area` (as a
    /// stack child would be) and placed at its top-left. `nodes` must stay alive until `place`.
    pub fn widths(l: *Layout, gpa: std.mem.Allocator, nodes: []const Node, area: Rect) Error!void {
        l.stage = .idle;
        l.bad = null;
        if (!(@abs(area.x) <= max_length and @abs(area.y) <= max_length and length(area.w) and
            length(area.h))) return error.InvalidValue;
        if (nodes.len > l.limits.nodes) return error.TooManyNodes;
        try l.out.ensureTotalCapacity(gpa, nodes.len);
        try l.levels.resize(gpa, 2 * nodes.len);
        try l.work.resize(gpa, nodes.len);
        l.nodes = nodes;
        l.area = area;
        try l.check();
        l.measure(X);
        l.assign(X);
        l.stage = .widths;
    }

    /// The width a leaf's content gets inside its padding: where to wrap it. After `widths`.
    pub fn innerWidth(l: Layout, i: u32) f32 {
        return @max(0, l.work.items[i].size[X] - l.nodes[i].pad.sum(X));
    }

    /// Step 2: a leaf's content height at `innerWidth(i)`, and its first baseline from the content
    /// top. It cannot be shortened below `h`.
    pub fn measured(l: *Layout, i: u32, h: f32, baseline: ?f32) Error!void {
        if (l.stage != .widths) return error.OutOfOrder;
        if (i >= l.nodes.len or l.nodes[i].end != i + 1 or !length(h) or
            (baseline != null and !(@abs(baseline.?) <= max_length)))
        {
            l.bad = i;
            return error.InvalidValue;
        }
        const w = &l.work.items[i];
        w.leaf_h = h;
        w.leaf_min_h = h;
        w.leaf_base = baseline;
    }

    /// Step 3: assigns heights and places every box. Then read `boxes()`.
    pub fn place(l: *Layout) Error!void {
        if (l.stage != .widths) return error.OutOfOrder;
        l.measure(Y);
        l.assign(Y);
        var i = l.nodes.len;
        while (i > 0) {
            i -= 1;
            l.work.items[i].base = l.baselineOf(@intCast(i), .final);
        }
        l.arrange();
        l.stage = .idle;
    }

    /// One `Box` per node, in tree order, from the last successful `place`. The slice is valid
    /// until the next `widths`, which may move the storage; copy what must outlive it.
    pub fn boxes(l: Layout) []const Box {
        return l.out.items;
    }

    // ---- checking ----

    fn check(l: *Layout) Error!void {
        const nodes = l.nodes;
        const work = l.work.items;
        if (nodes.len == 0) return;
        if (nodes[0].end != nodes.len) return l.fail(0, error.InvalidTree);
        for (nodes, work, 0..) |n, *w, iu| {
            const i: u32 = @intCast(iu);
            w.* = .{
                .parent = i,
                .depth = 1,
                .fit = .{ 0, 0 },
                .floor = .{ 0, 0 },
                .size = .{ 0, 0 },
                .leaf_h = n.content.h,
                .leaf_min_h = n.content.min_h orelse n.content.h,
                .leaf_base = n.content.baseline,
                .base_fit = null,
                .base = null,
            };
            if (i > 0) {
                // The parent is the nearest node before `i` whose subtree still covers it.
                var p = i - 1;
                while (nodes[p].end <= i) p = work[p].parent;
                if (n.end <= i or n.end > nodes[p].end) return l.fail(i, error.InvalidTree);
                w.parent = p;
                w.depth = work[p].depth + 1;
            }
            if (w.depth > l.limits.depth) return l.fail(i, error.TooDeep);
            if (!valid(n)) return l.fail(i, error.InvalidValue);
        }
    }

    fn fail(l: *Layout, i: u32, err: Error) Error {
        l.bad = i;
        return err;
    }

    fn valid(n: Node) bool {
        inline for (.{ n.w, n.h }) |s| {
            if (!length(s.min) or !(s.max >= s.min)) return false;
            switch (s.rule) {
                .fit, .grow => {},
                .fixed => |v| if (!length(v)) return false,
                .percent => |f| if (!(f >= 0 and f <= 1)) return false,
            }
        }
        inline for (.{ n.pad.left, n.pad.top, n.pad.right, n.pad.bottom, n.gap, n.content.w, n.content.h }) |v| {
            if (!length(v)) return false;
        }
        if (n.content.min_w) |m| if (!(m >= 0 and m <= n.content.w)) return false;
        if (n.content.min_h) |m| if (!(m >= 0 and m <= n.content.h)) return false;
        if (n.content.baseline) |b| if (!(@abs(b) <= max_length)) return false;
        if (!finite(n.scroll_x) or !finite(n.scroll_y)) return false;
        if (n.align_x == .baseline) return false;
        if (n.align_y == .baseline and n.dir != .row) return false;
        return true;
    }

    // ---- sizes ----

    /// What a child adds to its parent's content on axis `a`.
    fn contribution(l: Layout, c: u32, a: Axis, parent_scrolls: bool) f32 {
        const s = l.nodes[c].size(a);
        return switch (s.rule) {
            .fixed => |v| s.clamp(v),
            .percent => if (parent_scrolls) l.work.items[c].fit[a] else s.min,
            .fit, .grow => l.work.items[c].fit[a],
        };
    }

    /// Bottom-up: each node's fit size and floor on axis `a`.
    fn measure(l: *Layout, comptime a: Axis) void {
        const nodes = l.nodes;
        const work = l.work.items;
        var iu = nodes.len;
        while (iu > 0) {
            iu -= 1;
            const i: u32 = @intCast(iu);
            const n = nodes[i];
            var pref: f32 = 0;
            var floor: f32 = 0;
            if (n.end == i + 1) {
                pref = if (a == X) n.content.w else work[i].leaf_h;
                floor = if (a == X) n.content.min_w orelse n.content.w else work[i].leaf_min_h;
            } else {
                const scrolls = n.overflow(a) == .scroll;
                const on_main = n.main() == a;
                var count: u32 = 0;
                var c = i + 1;
                while (c < n.end) : (c = nodes[c].end) {
                    const cp = l.contribution(c, a, scrolls);
                    const cf = work[c].floor[a];
                    if (on_main) {
                        pref += cp;
                        floor += cf;
                    } else {
                        pref = @max(pref, cp);
                        floor = @max(floor, cf);
                    }
                    count += 1;
                }
                if (on_main and count > 1) {
                    const gaps = n.gap * @as(f32, @floatFromInt(count - 1));
                    pref += gaps;
                    floor += gaps;
                }
                if (a == Y and n.align_y == .baseline) {
                    if (l.group(i, .fit)) |g| pref = @max(pref, g[0] + g[1]);
                    // The largest ascent and descent can come from different children.
                    // Keep both when the parent shrinks this row.
                    if (l.group(i, .minimum)) |g| floor = @max(floor, @min(pref, g[0] + g[1]));
                }
            }
            const s = n.size(a);
            const pad = n.pad.sum(a);
            work[i].fit[a] = s.clamp(pref + pad);
            work[i].floor[a] = switch (s.rule) {
                .fixed => |v| s.clamp(v),
                .percent => s.min,
                .fit, .grow => if (n.overflow(a) != .visible) s.clamp(pad) else s.clamp(floor + pad),
            };
            if (a == Y) {
                work[i].base_fit = l.baselineOf(i, .fit);
                work[i].base = if (work[i].base_fit == null or work[i].floor[Y] == l.height(i, .fit))
                    work[i].base_fit
                else
                    l.baselineOf(i, .minimum);
            }
        }
    }

    /// Top-down: every node's size on axis `a`.
    fn assign(l: *Layout, comptime a: Axis) void {
        const nodes = l.nodes;
        const work = l.work.items;
        if (nodes.len == 0) return;
        work[0].size[a] = l.across(0, a, if (a == X) l.area.w else l.area.h, false);
        for (nodes, 0..) |n, iu| {
            const i: u32 = @intCast(iu);
            if (n.end == i + 1) continue;
            const inner = @max(0, work[i].size[a] - n.pad.sum(a));
            const scrolls = n.overflow(a) == .scroll;
            if (n.main() == a) {
                l.along(i, a, inner, scrolls);
            } else {
                var c = i + 1;
                while (c < n.end) : (c = nodes[c].end) work[c].size[a] = l.across(c, a, inner, scrolls);
            }
        }
    }

    /// A child's size across its parent's main axis (or in a stack), in `inner`.
    fn across(l: Layout, c: u32, a: Axis, inner: f32, scrolls: bool) f32 {
        const s = l.nodes[c].size(a);
        const w = l.work.items[c];
        return switch (s.rule) {
            .fixed => |v| s.clamp(v),
            .percent => |f| if (scrolls) w.fit[a] else s.clamp(f * inner),
            .grow => s.clamp(@max(inner, if (scrolls) w.fit[a] else w.floor[a])),
            .fit => if (scrolls) w.fit[a] else @max(@min(w.fit[a], inner), w.floor[a]),
        };
    }

    /// Sizes node `i`'s children along its main axis `a` in `inner`.
    fn along(l: *Layout, i: u32, a: Axis, inner: f32, scrolls: bool) void {
        const nodes = l.nodes;
        const work = l.work.items;
        const end = nodes[i].end;
        var count: u32 = 0;
        var c = i + 1;
        while (c < end) : (c = nodes[c].end) count += 1;
        const gaps = if (count > 1) nodes[i].gap * @as(f32, @floatFromInt(count - 1)) else 0;
        const avail = @max(0, inner - gaps);
        var total: f32 = 0;
        c = i + 1;
        while (c < end) : (c = nodes[c].end) {
            const s = nodes[c].size(a);
            const v = switch (s.rule) {
                .fixed => |v| s.clamp(v),
                .percent => |f| if (scrolls) work[c].fit[a] else s.clamp(f * avail),
                .fit, .grow => work[c].fit[a],
            };
            work[c].size[a] = v;
            total += v;
        }
        const free = inner - gaps - total;
        if (free > 0) {
            l.spread(i, a, free, .grow);
        } else if (free < 0 and !scrolls) {
            l.spread(i, a, -free, .shrink);
        }
    }

    /// Moves the eligible children of `i` towards one level, spending at most `amount`. Growing,
    /// the smallest `grow` children rise together and each stops at its `max`. Shrinking, the
    /// largest `fit` and `grow` children fall together and each stops at its floor. Works in a
    /// signed space where both are "raise towards a cap": sorts the starts and caps, then walks
    /// the breakpoints once, so a row of n children costs O(n log n).
    fn spread(l: *Layout, i: u32, a: Axis, amount: f32, comptime mode: enum { grow, shrink }) void {
        const nodes = l.nodes;
        const work = l.work.items;
        const end = nodes[i].end;
        const sign: f32 = if (mode == .grow) 1 else -1;
        const Item = struct {
            fn get(n: Node, w: Work, ax: Axis, sg: f32) ?[2]f32 {
                const s = n.size(ax);
                const ok = switch (s.rule) {
                    .grow => true,
                    .fit => mode == .shrink,
                    .fixed, .percent => false,
                };
                if (!ok) return null;
                const b = sg * w.size[ax];
                const cap = sg * (if (mode == .grow) s.max else w.floor[ax]);
                return if (b < cap) .{ b, cap } else null;
            }
        };
        const half = l.levels.items.len / 2;
        const starts = l.levels.items[0..half];
        const caps = l.levels.items[half..];
        var k: usize = 0;
        var c = i + 1;
        while (c < end) : (c = nodes[c].end) {
            const it = Item.get(nodes[c], work[c], a, sign) orelse continue;
            starts[k] = it[0];
            caps[k] = it[1];
            k += 1;
        }
        if (k == 0) return;
        std.sort.pdq(f32, starts[0..k], {}, std.sort.asc(f32));
        std.sort.pdq(f32, caps[0..k], {}, std.sort.asc(f32));
        // The children moving at `level` number (starts <= level) - (caps <= level), because each
        // start is below its cap.
        var level = starts[0];
        var left = amount;
        var moving: usize = 0;
        var s: usize = 0;
        var e: usize = 0;
        // Each round passes at least one breakpoint, so 2k + 1 rounds always suffice.
        for (0..2 * k + 1) |_| {
            while (s < k and starts[s] <= level) : (s += 1) moving += 1;
            while (e < k and caps[e] <= level) : (e += 1) moving -= 1;
            const next = @min(if (s < k) starts[s] else inf, if (e < k) caps[e] else inf);
            if (moving == 0) {
                if (next == inf) break;
                level = next;
                continue;
            }
            const slope: f32 = @floatFromInt(moving);
            const step = next - level;
            if (step * slope >= left) {
                level += left / slope;
                break;
            }
            left -= step * slope;
            level = next;
        }
        c = i + 1;
        while (c < end) : (c = nodes[c].end) {
            const it = Item.get(nodes[c], work[c], a, sign) orelse continue;
            work[c].size[a] = sign * @max(it[0], @min(level, it[1]));
        }
    }

    // ---- baselines ----

    const When = enum { minimum, fit, final };

    fn height(l: Layout, c: u32, comptime when: When) f32 {
        return switch (when) {
            .minimum => l.work.items[c].floor[Y],
            .fit => l.contribution(c, Y, false),
            .final => l.work.items[c].size[Y],
        };
    }

    fn baseOf(l: Layout, c: u32, comptime when: When) ?f32 {
        return switch (when) {
            .fit => l.work.items[c].base_fit,
            .minimum, .final => l.work.items[c].base,
        };
    }

    /// The tallest ascent and descent among the children of row `i` with a baseline.
    fn group(l: Layout, i: u32, comptime when: When) ?[2]f32 {
        var asc: f32 = -inf;
        var desc: f32 = -inf;
        var c = i + 1;
        while (c < l.nodes[i].end) : (c = l.nodes[c].end) {
            const b = l.baseOf(c, when) orelse continue;
            asc = @max(asc, b);
            desc = @max(desc, l.height(c, when) - b);
        }
        return if (asc == -inf) null else .{ asc, desc };
    }

    /// A baseline row's shared line, from the top of its inner box.
    fn line(l: Layout, i: u32, inner: f32, comptime when: When) ?f32 {
        const g = l.group(i, when) orelse return null;
        return @max(0, inner - (g[0] + g[1])) / 2 + g[0];
    }

    fn offset(how: Align, inner: f32, size: f32) f32 {
        const spare = @max(0, inner - size);
        return switch (how) {
            .start => 0,
            .center, .baseline => spare / 2,
            .end => spare,
        };
    }

    /// Where child `c` of node `i` starts across `a` (not the main axis), from the inner box.
    fn crossAt(l: Layout, i: u32, c: u32, a: Axis, inner: f32, size: f32, row_line: ?f32, comptime when: When) f32 {
        if (a == Y) if (row_line) |ln| if (l.baseOf(c, when)) |b| return ln - b;
        return offset(l.nodes[i].alignment(a), inner, size);
    }

    /// Node `i`'s first baseline from its top: a leaf's own, a baseline row's line, or else the
    /// first child (in build order) that has one.
    fn baselineOf(l: Layout, i: u32, comptime when: When) ?f32 {
        const n = l.nodes[i];
        if (n.overflow_y == .scroll) return null;
        if (n.end == i + 1) return if (l.work.items[i].leaf_base) |b| n.pad.top + b else null;
        const own = l.height(i, when);
        const inner = @max(0, own - n.pad.sum(Y));
        if (n.dir == .column) {
            var total: f32 = 0;
            var count: f32 = 0;
            var c = i + 1;
            while (c < n.end) : (c = l.nodes[c].end) {
                total += l.height(c, when);
                count += 1;
            }
            var pos = n.pad.top + offset(n.align_y, inner, total + n.gap * @max(count - 1, 0));
            c = i + 1;
            while (c < n.end) : (c = l.nodes[c].end) {
                if (l.baseOf(c, when)) |b| return pos + b;
                pos += l.height(c, when) + n.gap;
            }
            return null;
        }
        const row_line = if (n.align_y == .baseline) l.line(i, inner, when) else null;
        if (row_line) |ln| return n.pad.top + ln;
        var c = i + 1;
        while (c < n.end) : (c = l.nodes[c].end) {
            if (l.baseOf(c, when)) |b| return n.pad.top + l.crossAt(i, c, Y, inner, l.height(c, when), null, when) + b;
        }
        return null;
    }

    // ---- placement ----

    /// Top-down: absolute rects, clips and content extents. Siblings along an axis share edges
    /// exactly: each starts at the float its predecessor ended at (plus the gap).
    fn arrange(l: *Layout) void {
        const nodes = l.nodes;
        const work = l.work.items;
        l.out.items.len = nodes.len;
        const out = l.out.items;
        if (nodes.len == 0) return;
        out[0].rect = .{ .x = l.area.x, .y = l.area.y, .w = work[0].size[X], .h = work[0].size[Y] };
        out[0].clip = l.area;
        for (nodes, 0..) |n, iu| {
            const i: u32 = @intCast(iu);
            const rect = out[i].rect;
            const inner: [2]f32 = .{ @max(0, rect.w - n.pad.sum(X)), @max(0, rect.h - n.pad.sum(Y)) };
            const row_line = if (n.align_y == .baseline) l.line(i, inner[Y], .final) else null;
            // The children's extent from the inner box's start, per axis.
            var span: [2]f32 = .{ 0, 0 };
            if (n.end == i + 1) {
                // What the leaf cannot lose: wrapped text at its width is no overflow.
                span = .{ n.content.min_w orelse n.content.w, work[i].leaf_min_h };
            } else {
                var count: f32 = 0;
                var c = i + 1;
                while (c < n.end) : (c = nodes[c].end) {
                    inline for (.{ X, Y }) |a| {
                        const s = work[c].size[a];
                        if (n.main() == a) {
                            span[a] += s;
                        } else {
                            span[a] = @max(span[a], l.crossAt(i, c, a, inner[a], s, row_line, .final) + s);
                        }
                    }
                    count += 1;
                }
                if (n.main()) |m| span[m] += n.gap * @max(count - 1, 0);
            }
            var off: [2]f32 = .{ 0, 0 };
            var content = rect;
            var clip = out[i].clip;
            inline for (.{ X, Y }) |a| {
                const full = @max(rect.len(a), n.pad.sum(a) + span[a]);
                if (n.overflow(a) == .scroll) off[a] = @min(@max(n.scroll(a), 0), full - rect.len(a));
                if (a == X) {
                    content.x -= off[X];
                    content.w = full;
                } else {
                    content.y -= off[Y];
                    content.h = full;
                }
                if (n.overflow(a) != .visible) clip = clip.cut(rect, a);
            }
            out[i].content = content;
            out[i].baseline = if (work[i].base) |b| rect.y + b else null;
            if (n.end == i + 1) continue;

            const origin: [2]f32 = .{ content.x + n.pad.left, content.y + n.pad.top };
            var pos: f32 = 0;
            if (n.main()) |m| pos = origin[m] + offset(n.alignment(m), inner[m], span[m]);
            var c = i + 1;
            while (c < n.end) : (c = nodes[c].end) {
                var at: [2]f32 = undefined;
                inline for (.{ X, Y }) |a| {
                    if (n.main() == a) {
                        at[a] = pos;
                        pos = pos + work[c].size[a] + n.gap;
                    } else {
                        at[a] = origin[a] + l.crossAt(i, c, a, inner[a], work[c].size[a], row_line, .final);
                    }
                }
                out[c].rect = .{ .x = at[X], .y = at[Y], .w = work[c].size[X], .h = work[c].size[Y] };
                out[c].clip = clip;
            }
        }
    }
};

fn finite(v: f32) bool {
    return std.math.isFinite(v);
}

/// From 0 to `max_length` (false for NaN).
fn length(v: f32) bool {
    return v >= 0 and v <= max_length;
}

test {
    _ = @import("layout_test.zig");
}
