//! Fitting letters to the pixel grid.
//!
//! A stroke 1.3 pixels thick that starts anywhere is grey on both sides, and the next letter's, which starts
//! elsewhere, is grey in another way. That is what makes small text look soft and uneven: where strokes land on
//! the grid matters more than any filter (Hersch, Bétrisey, Bur, Gürtler: "Perceptually tuned generation of
//! grayscale fonts", 1995). So, before a glyph is rasterised:
//!
//! - its level edges go to whole pixels: the baseline, the height of "x", capitals, ascenders and descenders
//!   first, the same for every letter of a face, then the bars between them ("e", "A", "=", "→");
//! - what lies between moves along evenly, so that curves stay curves;
//! - an upright stroke may move sideways by at most a quarter of a pixel, if that makes one of its sides crisp.
//!
//! Widths and spacing stay the designer's, as FreeType's light hinting, Adobe's CFF rasteriser and DirectWrite
//! have it: the letters' shapes are changed only up and down, and a line is as long as `measure` says at every
//! size. No hinting program of a font is run. Big text has pixels enough: fitting fades out between
//! `Grid.whole` and `Grid.none_from` pixels an em, so nothing jumps while large text grows.
//!
//! `cache.GlyphCache` keeps each face's `Zones`, reads a glyph into an `Outline` once, and draws it through two
//! `Warp`s.

const std = @import("std");
const Font = @import("font.zig").Font;

/// How letters are fitted to the pixel grid (`cache.GlyphCache.Options.grid`).
pub const Grid = struct {
    /// Level strokes on whole pixels.
    level: bool = true,
    /// The most an upright stroke moves sideways, in device pixels. 0.25 is sharper and as even as 0; 0.5 is
    /// sharper still, but spacing starts to look uneven.
    sideways: f32 = 0.25,

    /// Letters as the font has them, to the last bit.
    pub const off: Grid = .{ .level = false, .sideways = 0 };

    /// Fitted in full up to this many device pixels an em.
    pub const whole = 40;
    /// Not at all from here.
    pub const none_from = 72;

    /// How much of the fitting is done at `px_size` device pixels an em, 0 to 1.
    pub fn strength(px_size: f32) f32 {
        if (!(px_size < none_from)) return 0; // also NaN
        return @min((none_from - px_size) / (none_from - whole), 1);
    }

    /// The warps for a glyph at `per_unit` pixels a font unit, whose origin is `phase` of a pixel right of a
    /// whole one. `advance` is in font units.
    pub fn warps(g: Grid, zones: *const Zones, o: *const Outline, per_unit: f32, phase: f32, advance: f32) Warps {
        var w: Warps = .{};
        const em = zones.em;
        const k = strength(em * per_unit);
        if (!(k > 0) or !(em > 0)) return w;
        if (g.level) {
            var level: Edges = .{ .em = em };
            level.read(o, false);
            w.up = fitLevel(zones, &level, o, per_unit);
            w.up.weaken(k);
        }
        if (g.sideways > 0) {
            var walls: Edges = .{ .em = em };
            walls.read(o, true);
            w.across = settle(@min(g.sideways, 0.5) * k, &walls, o, per_unit, phase, advance);
        }
        return w;
    }
};

/// A glyph's moves in both directions.
pub const Warps = struct { up: Warp = .{}, across: Warp = .{} };

/// An outline kept, in font units, with its box: read from the font once, measured, then drawn. A sink for
/// `Font.outline`.
pub const Outline = struct {
    gpa: std.mem.Allocator,
    steps: std.ArrayList(Step) = .empty,
    /// Memory ran out: `steps` ends early.
    short: bool = false,
    /// Twice the area inside, less than 0 when it is drawn clockwise, as TrueType says to.
    area: f32 = 0,
    pen: [2]f32 = .{ 0, 0 },
    start: [2]f32 = .{ 0, 0 },
    /// The box around the points. A curve stays between its points, so they are enough. The box in the font's own
    /// header isn't asked: an instance's points are elsewhere, and a font may say it wrong.
    lo: [2]f32 = @splat(std.math.inf(f32)),
    hi: [2]f32 = @splat(-std.math.inf(f32)),

    /// One step of the pen, to `to`; `by` is a curve's control point.
    pub const Step = struct {
        kind: enum { move, line, quad, close },
        by: [2]f32 = .{ 0, 0 },
        to: [2]f32 = .{ 0, 0 },
    };

    /// Frees the memory.
    pub fn deinit(o: *Outline) void {
        o.steps.deinit(o.gpa);
        o.* = undefined;
    }

    /// Ready for another glyph.
    pub fn reset(o: *Outline) void {
        o.steps.clearRetainingCapacity();
        o.short = false;
        o.area = 0;
        o.pen = .{ 0, 0 };
        o.start = .{ 0, 0 };
        o.lo = @splat(std.math.inf(f32));
        o.hi = @splat(-std.math.inf(f32));
    }

    /// Whether there is nothing in it, as in a space.
    pub fn empty(o: *const Outline) bool {
        return !(o.lo[0] <= o.hi[0] and o.lo[1] <= o.hi[1]);
    }

    fn reach(o: *Outline, x: f32, y: f32) void {
        o.lo = .{ @min(o.lo[0], x), @min(o.lo[1], y) };
        o.hi = .{ @max(o.hi[0], x), @max(o.hi[1], y) };
    }
    fn put(o: *Outline, s: Step) void {
        const to = if (s.kind == .close) o.start else s.to;
        if (s.kind == .move) o.start = to else o.area += o.pen[0] * to[1] - to[0] * o.pen[1];
        o.pen = to;
        o.steps.append(o.gpa, s) catch {
            o.short = true;
        };
    }
    /// See `draw.Raster`.
    pub fn moveTo(o: *Outline, x: f32, y: f32) void {
        o.reach(x, y);
        o.put(.{ .kind = .move, .to = .{ x, y } });
    }
    /// See `draw.Raster`.
    pub fn lineTo(o: *Outline, x: f32, y: f32) void {
        o.reach(x, y);
        o.put(.{ .kind = .line, .to = .{ x, y } });
    }
    /// See `draw.Raster`.
    pub fn quadTo(o: *Outline, cx: f32, cy: f32, x: f32, y: f32) void {
        o.reach(cx, cy);
        o.reach(x, y);
        o.put(.{ .kind = .quad, .by = .{ cx, cy }, .to = .{ x, y } });
    }
    /// See `draw.Raster`.
    pub fn close(o: *Outline) void {
        o.put(.{ .kind = .close });
    }

    /// Draws it with `r`: `r.scale` pixels a unit, its origin at `r.origin_x`, `r.origin_y`, moved by `w`.
    pub fn draw(o: *const Outline, r: anytype, w: *const Warps) void {
        const s = r.scale;
        for (o.steps.items) |*step| {
            const by = place(r, w, step.by, s);
            const to = place(r, w, step.to, s);
            switch (step.kind) {
                .move => {
                    r.pen = to;
                    r.start = to;
                },
                .line => {
                    r.line(r.pen, to);
                    r.pen = to;
                },
                .quad => {
                    r.quad(r.pen, by, to);
                    r.pen = to;
                },
                .close => r.close(),
            }
        }
    }

    inline fn place(r: anytype, w: *const Warps, p: [2]f32, s: f32) [2]f32 {
        return .{ r.origin_x + w.across.at(p[0] * s), r.origin_y - w.up.at(p[1] * s) };
    }
};

/// The most edges looked at. A glyph with more (some of Chinese and Japanese, ornaments) is drawn as it is:
/// it has no room to move anything.
const most_edges = 48;

/// Places before and after, in pixels from the origin, rising. Between two of them everything moves in
/// proportion; past the last one, along with it.
pub const Warp = struct {
    from: [most_knots]f32 = undefined,
    to: [most_knots]f32 = undefined,
    n: usize = 0,

    const most_knots = most_edges + 4;

    /// Where `v` goes.
    pub fn at(w: *const Warp, v: f32) f32 {
        if (w.n == 0) return v;
        if (!(v > w.from[0])) return v + (w.to[0] - w.from[0]);
        for (1..w.n) |i| if (v <= w.from[i]) {
            const t = (v - w.from[i - 1]) / (w.from[i] - w.from[i - 1]);
            return w.to[i - 1] + t * (w.to[i] - w.to[i - 1]);
        };
        return v + (w.to[w.n - 1] - w.from[w.n - 1]);
    }

    /// Where a stroke at `v` would like to go. Past the last place it follows less the farther it is: an accent goes
    /// along with its letter, but the top of an "f" stays by the tops of "l" and "d". `em` is in pixels.
    fn near(w: *const Warp, v: f32, em: f32) f32 {
        if (w.n == 0) return v;
        const past = @max(w.from[0] - v, v - w.from[w.n - 1], 0);
        return v + (w.at(v) - v) * @max(1 - past / (em * 0.25), 0);
    }

    /// Adds a place, unless that would turn round or squeeze by nearly half what is there.
    fn put(w: *Warp, from: f32, to: f32) bool {
        return w.putMeeting(from, to, 0);
    }

    /// `put`, but a place less than `meets` from the next may go where that one goes. "n" and "a" end flat on one
    /// side and round on the other, a little further: were only one of them put on the pixel's edge, the other would
    /// be a faint row beyond it.
    fn putMeeting(w: *Warp, from: f32, to: f32, meets: f32) bool {
        if (w.n == w.from.len or !std.math.isFinite(from) or !std.math.isFinite(to)) return false;
        var i: usize = 0;
        while (i < w.n and w.from[i] < from) i += 1;
        if (i > 0 and !roomy(from - w.from[i - 1], to - w.to[i - 1], meets)) return false;
        if (i < w.n and !roomy(w.from[i] - from, w.to[i] - to, meets)) return false;
        std.mem.copyBackwards(f32, w.from[i + 1 .. w.n + 1], w.from[i..w.n]);
        std.mem.copyBackwards(f32, w.to[i + 1 .. w.n + 1], w.to[i..w.n]);
        w.from[i] = from;
        w.to[i] = to;
        w.n += 1;
        return true;
    }
    fn roomy(before: f32, after: f32, meets: f32) bool {
        if (before > 0 and before < meets and after >= 0) return true;
        return before >= 0.02 and after >= before * 0.55;
    }

    /// Both sides of a stroke, or neither.
    fn putStroke(w: *Warp, low: f32, low_to: f32, top: f32, top_to: f32) bool {
        const was = w.*;
        if (w.put(low, low_to) and w.put(top, top_to)) return true;
        w.* = was;
        return false;
    }

    /// Goes only `k` of the way.
    fn weaken(w: *Warp, k: f32) void {
        for (w.from[0..w.n], w.to[0..w.n]) |f, *t| t.* = f + (t.* - f) * k;
    }
};

/// A level piece of an outline (or an upright one, when read `turned`), in font units.
const Edge = struct {
    /// How high.
    y: f32,
    /// From where to where, and how much of that is edge.
    x0: f32,
    x1: f32,
    len: f32,
    /// Ink is below it.
    top: bool,
    /// The top of a curve, not a straight piece.
    round: bool,
};

const Edges = struct {
    list: [most_edges]Edge = undefined,
    n: usize = 0,
    em: f32,
    /// There were more.
    full: bool = false,
    /// The font draws its outlines the other way round.
    backwards: bool = false,

    /// Finds the level pieces, those less than about 3 degrees off, and joins the ones at one height. `turned`
    /// finds the upright ones: a stroke's left side is its top, and `y` is counted leftwards.
    fn read(e: *Edges, o: *const Outline, comptime turned: bool) void {
        e.backwards = o.area > 0;
        var pen: [2]f32 = .{ 0, 0 };
        var start = pen;
        for (o.steps.items) |*s| {
            const to = turn(s.to, turned);
            switch (s.kind) {
                .move => {
                    pen = to;
                    start = to;
                },
                .line => {
                    e.line(pen, to);
                    pen = to;
                },
                .quad => {
                    e.quad(pen, turn(s.by, turned), to);
                    pen = to;
                },
                .close => {
                    e.line(pen, start);
                    pen = start;
                },
            }
        }
    }
    inline fn turn(p: [2]f32, comptime turned: bool) [2]f32 {
        return if (turned) .{ p[1], -p[0] } else p;
    }

    const slope = 0.06;

    fn line(e: *Edges, a: [2]f32, b: [2]f32) void {
        if (@abs(b[1] - a[1]) <= @abs(b[0] - a[0]) * slope) e.add((a[1] + b[1]) / 2, a[0], b[0], false);
    }
    fn quad(e: *Edges, a: [2]f32, c: [2]f32, b: [2]f32) void {
        const up = c[1] - a[1];
        const down = b[1] - c[1];
        // The curve turns between its ends: there it is level, and this long.
        if (up * down < 0) {
            const t = up / (up - down);
            const l0 = a[0] + t * (c[0] - a[0]);
            const l1 = c[0] + t * (b[0] - c[0]);
            const y0 = a[1] + t * up;
            return e.add(y0, l0, l1, true);
        }
        if (@abs(up) <= @abs(c[0] - a[0]) * slope) e.add(a[1], a[0], c[0], true);
        if (@abs(down) <= @abs(b[0] - c[0]) * slope) e.add(b[1], c[0], b[0], true);
    }

    fn add(e: *Edges, y: f32, xa: f32, xb: f32, round: bool) void {
        const len = @abs(xb - xa);
        if (!(len >= e.em * 0.012)) return; // also NaN
        // Outlines turn clockwise round their ink: going right, it is below.
        const top = (xb > xa) != e.backwards;
        const x0 = @min(xa, xb);
        const x1 = @max(xa, xb);
        for (e.list[0..e.n]) |*o| if (o.top == top and @abs(o.y - y) < e.em * 0.006) {
            // The longest piece says how high.
            if (len > o.len) o.y = y;
            o.x0 = @min(o.x0, x0);
            o.x1 = @max(o.x1, x1);
            o.len += len;
            o.round = o.round and round;
            return;
        };
        if (e.n == e.list.len) {
            e.full = true;
            return;
        }
        e.list[e.n] = .{ .y = y, .x0 = x0, .x1 = x1, .len = len, .top = top, .round = round };
        e.n += 1;
    }

    /// The edge under the top edge `i` that ends its stroke, among those not `taken`: the nearest, less than
    /// `most` away, with at least `share` font units above each other.
    fn under(e: *const Edges, i: usize, taken: *const [most_edges]bool, share: f32) ?usize {
        const t = &e.list[i];
        var best = e.em * 0.24;
        var found: ?usize = null;
        for (e.list[0..e.n], 0..) |*b, j| {
            if (b.top or taken[j]) continue;
            const d = t.y - b.y;
            if (d <= e.em * 0.012 or d >= best) continue;
            if (@min(t.x1, b.x1) - @max(t.x0, b.x0) < share) continue;
            best = d;
            found = j;
        }
        return found;
    }
};

/// Heights that the letters of a face share, in font units.
pub const Zones = struct {
    list: [8]Zone = undefined,
    n: usize = 0,
    em: f32 = 0,
    /// The line's own top and bottom. What reaches them may join what is above and below it, as box-drawing does.
    ascent: f32 = 0,
    descent: f32 = 0,
    /// The height of "o", which most letters have. 0: the font has none.
    small: f32 = 0,

    /// One of them: where flat letters end, and round ones, which go a little past it to look as tall.
    const Zone = struct { flat: f32, round: f32, top: bool };

    /// How far round letters go past flat ones at most, in ems.
    const most_past = 0.035;

    /// Measures some letters of `font`, in `o`. A font without them has no zones, and only its strokes are fitted.
    pub fn of(font: *const Font, o: *Outline) error{OutOfMemory}!Zones {
        var z: Zones = .{ .em = font.units_per_em, .ascent = font.ascender, .descent = font.descender };
        try z.add(font, o, "xzv", "oec", true);
        if (z.n > 0) z.small = @max(z.list[0].flat, z.list[0].round);
        try z.add(font, o, "HEZ", "OCS", true);
        try z.add(font, o, "147", "038", true);
        try z.add(font, o, "ldk", "f", true);
        try z.add(font, o, "xzH", "oeO", false);
        try z.add(font, o, "pq", "gj", false);
        return z;
    }

    fn add(z: *Zones, font: *const Font, o: *Outline, flats: []const u8, rounds: []const u8, top: bool) error{OutOfMemory}!void {
        const flat = try middle(font, o, flats, top) orelse return;
        var round = try middle(font, o, rounds, top) orelse flat;
        if (@abs(round - flat) > z.em * most_past) round = flat;
        for (z.list[0..z.n]) |*had| if (had.top == top and @abs(had.flat - flat) < z.em * 0.012) return;
        z.list[z.n] = .{ .flat = flat, .round = round, .top = top };
        z.n += 1;
    }

    /// The middle one of what the letters reach, so that one odd letter doesn't matter.
    fn middle(font: *const Font, o: *Outline, letters: []const u8, top: bool) error{OutOfMemory}!?f32 {
        var v: [4]f32 = undefined;
        var n: usize = 0;
        for (letters) |c| {
            const g = font.glyphIndex(c);
            if (g == 0) continue;
            o.reset();
            font.outline(g, o, .identity) catch continue;
            // Heights measured without all the letters would be kept.
            if (o.short) return error.OutOfMemory;
            if (o.empty()) continue;
            v[n] = if (top) o.hi[1] else o.lo[1];
            n += 1;
        }
        if (n == 0) return null;
        std.mem.sort(f32, v[0..n], {}, std.sort.asc(f32));
        return v[n / 2];
    }

    /// How much taller all letters are drawn, so that the small ones are a whole number of pixels high and the
    /// capitals keep their proportion to them. FreeType's rule, which is what text in a browser looks like on Linux:
    /// up from three eighths of a pixel on, as small text gains more from a pixel than it loses by missing one.
    /// 14 px Inter: "x" from 7.7 to 8 pixels, and so "H" from 10.2 to 11.
    fn lift(z: *const Zones, per_unit: f32) f32 {
        const tall = z.small * per_unit;
        if (!(tall > 1)) return 1; // also NaN
        const by = @floor(tall + 0.625) / tall - 1;
        const px = z.em * per_unit;
        // Not where that would be two pixels for a tall letter. It ends before the rest of the fitting does: a
        // headline that grows would hop.
        return if (@abs(by) * px < 2) 1 + by * std.math.clamp((56 - px) / (56 - Grid.whole), 0, 1) else 1;
    }

    /// Where the edge `e` belongs, in pixels, if it is at a height that letters share.
    fn place(z: *const Zones, e: *const Edge, per_unit: f32) ?f32 {
        for (z.list[0..z.n]) |*v| {
            if (v.top != e.top) continue;
            const near = z.em * 0.006;
            if (!(e.y >= @min(v.flat, v.round) - near and e.y <= @max(v.flat, v.round) + near)) continue;
            // Going past it a little is for sizes that can show it: less than about a third of a pixel only blurs.
            const past = (e.y - v.flat) * per_unit;
            return @round(v.flat * per_unit * z.lift(per_unit)) + past * std.math.clamp((@abs(past) - 0.35) / 0.35, 0, 1);
        }
        return null;
    }
};

/// How thick a stroke `t` pixels thick is drawn: nearly whole ones a good way to whole, so that both sides are
/// crisp. The others keep their weight, and one side is.
fn thickness(t: f32) f32 {
    const whole = @max(1, @round(t));
    const off = @abs(whole - t);
    return t + (whole - t) * 0.7 * std.math.clamp((0.4 - off) / 0.2, 0, 1);
}

/// Level strokes on whole pixels. See the module doc.
fn fitLevel(zones: *const Zones, edges: *const Edges, o: *const Outline, per_unit: f32) Warp {
    var w: Warp = .{};
    if (edges.full or edges.n == 0) return w;
    const em = zones.em;
    const e = edges.list[0..edges.n];
    // What reaches the line's top or bottom stays there.
    if (zones.descent < 0 and o.lo[1] <= zones.descent + em * 0.004) _ = w.put(o.lo[1] * per_unit, o.lo[1] * per_unit);
    if (zones.ascent > 0 and o.hi[1] >= zones.ascent - em * 0.004) _ = w.put(o.hi[1] * per_unit, o.hi[1] * per_unit);

    var home: [most_edges]?f32 = undefined;
    for (e, home[0..e.len]) |*g, *h| h.* = zones.place(g, per_unit);
    // The other side of each stroke.
    var mate: [most_edges]?usize = @splat(null);
    var taken: [most_edges]bool = @splat(false);
    for (e, 0..) |*g, i| if (g.top) {
        const j = edges.under(i, &taken, -em * 0.02) orelse continue;
        taken[j] = true;
        mate[i] = j;
        mate[j] = i;
    };
    // The heights that letters share come first, and take their strokes along.
    for (e, 0..) |*g, i| if (home[i]) |to| {
        if (!w.putMeeting(g.y * per_unit, to, em * Zones.most_past * per_unit)) continue;
        const j = mate[i] orelse continue;
        if (home[j] != null) continue;
        const t = thickness(@abs(e[j].y - g.y) * per_unit);
        _ = w.put(e[j].y * per_unit, if (g.top) to - t else to + t);
    };
    // Every letter stands on the line, also one with no level foot, as a thin "t".
    _ = w.put(0, 0);
    // Then the strokes between, the longest first, each to the nearer pixel edge above or below it.
    var done: [most_edges]bool = @splat(false);
    while (true) {
        var pick: ?usize = null;
        var longest: f32 = 0;
        for (e, 0..) |*g, i| {
            if (!g.top or done[i] or home[i] != null) continue;
            const j = mate[i] orelse continue;
            if (home[j] != null or g.len + e[j].len <= longest) continue;
            longest = g.len + e[j].len;
            pick = i;
        }
        const i = pick orelse break;
        done[i] = true;
        const top = e[i].y * per_unit;
        const low = e[mate[i].?].y * per_unit;
        const t = thickness(top - low);
        const want = (w.near(top, em * per_unit) + w.near(low, em * per_unit) - t) / 2;
        const by_low = @round(want);
        const by_top = @round(want + t) - t;
        const low_nearer = @abs(by_low - want) <= @abs(by_top - want);
        for ([_]f32{ if (low_nearer) by_low else by_top, if (low_nearer) by_top else by_low }) |at|
            if (w.putStroke(low, at, top, at + t)) break;
    }
    // Then what has no other side: the top of a "t".
    for (e, 0..) |*g, i| {
        if (home[i] != null or mate[i] != null or g.round or g.y < 0 or g.y > em) continue;
        const y = g.y * per_unit;
        _ = w.put(y, @round(w.near(y, em * per_unit)));
    }
    return w;
}

/// Moves each upright stroke by at most `most` pixels, if one of its sides is between two pixels then.
fn settle(most: f32, edges: *const Edges, o: *const Outline, per_unit: f32, phase: f32, advance: f32) Warp {
    var w: Warp = .{};
    if (edges.full or edges.n < 2) return w;
    const em = edges.em;
    const e = edges.list[0..edges.n];
    // What reaches the next letter's place stays there, to join it.
    if (o.lo[0] <= em * 0.002) _ = w.put(o.lo[0] * per_unit, o.lo[0] * per_unit);
    if (o.hi[0] >= advance - em * 0.002) _ = w.put(o.hi[0] * per_unit, o.hi[0] * per_unit);
    var taken: [most_edges]bool = @splat(false);
    while (true) {
        // The tallest stroke left.
        var pick: ?[2]usize = null;
        var tallest = em * 0.18;
        for (e, 0..) |*l, i| {
            if (!l.top or taken[i]) continue;
            const j = edges.under(i, &taken, 0) orelse continue;
            const tall = @min(l.len, e[j].len);
            if (tall <= tallest) continue;
            tallest = tall;
            pick = .{ i, j };
        }
        const i, const j = pick orelse return w;
        taken[i] = true;
        taken[j] = true;
        // Read turned, so left is up.
        const left = -e[i].y * per_unit;
        const right = -e[j].y * per_unit;
        const by_left = @round(left + phase) - (left + phase);
        const by_right = @round(right + phase) - (right + phase);
        const nearer = if (@abs(by_left) <= @abs(by_right)) by_left else by_right;
        // One that would go too far holds its place, so that its neighbours don't take it along.
        const by = if (@abs(nearer) <= most) nearer else 0;
        _ = w.putStroke(left, left + by, right, right + by);
    }
}

const testing = std.testing;
const draw_mod = @import("draw");

/// A face's glyph drawn in the middle of a `side` square, as `cache` draws it: its rows, summed and at their most.
const Drawn = struct {
    const side = 160;
    const base = 120;
    mask: [side * side]f32 = undefined,

    fn of(d: *Drawn, font: *const Font, code: u21, px: f32, phase: f32, how: Grid) !Warps {
        const buf = try testing.allocator.alloc(f32, (side + 2) * side);
        defer testing.allocator.free(buf);
        var o: Outline = .{ .gpa = testing.allocator };
        defer o.deinit();
        const zones: Zones = try .of(font, &o);
        o.reset();
        const g = font.glyphIndex(code);
        try testing.expect(g != 0);
        try font.outline(g, &o, .identity);
        const w = how.warps(&zones, &o, px / font.units_per_em, phase, font.advance(g));
        var r: draw_mod.Raster = .init(buf, side, side);
        r.scale = px / font.units_per_em;
        r.origin_x = 40 + phase;
        r.origin_y = base;
        o.draw(&r, &w);
        @memset(&d.mask, 0);
        r.finish(&d.mask);
        return w;
    }
    fn most(d: *const Drawn, row: usize) f32 {
        var v: f32 = 0;
        for (d.mask[row * side ..][0..side]) |x| v = @max(v, x);
        return v;
    }
    fn total(d: *const Drawn) f32 {
        var v: f32 = 0;
        for (d.mask) |x| v += x;
        return v;
    }
    fn top(d: *const Drawn) usize {
        for (0..side) |y| if (d.most(y) > 0.02) return y;
        return side;
    }
};

test "letters stand on whole pixels and end on them, at every size and weight, all of a kind at one height" {
    const varied: Font = try .init(@embedFile("inter_variable"));
    const plain: Font = try .init(@embedFile("inter_medium"));
    var d: Drawn = .{};
    for ([_]*const Font{ &plain, &varied }) |font| {
        var px: f32 = 10;
        while (px <= Grid.whole) : (px += 0.8125) for ([_][]const u8{ "xzvuoeacsnmr", "HETIOCZBDSPR", "0123456789" }) |kind| {
            var height: ?usize = null;
            for (kind) |code| for ([_]f32{ 0, 0.25, 0.75 }) |phase| {
                _ = try d.of(font, code, px, phase, .{});
                // Nothing hangs below the line, but the round letters of big text, a little.
                try testing.expect(d.most(Drawn.base) < @as(f32, if (px < 30) 0.1 else 0.3));
                try testing.expect(d.most(Drawn.base - 1) > 0.4);
                const top = d.top();
                try testing.expect(d.most(top) > 0.5 or d.most(top) < 0.1);
                const seen = if (d.most(top) < 0.1) top + 1 else top;
                try testing.expectEqual(height orelse seen, seen);
                height = seen;
            };
        };
    }
}

test "letters are as tall as FreeType's light hinting makes them, which browsers use on Linux" {
    // Inter Medium with FT_LOAD_TARGET_LIGHT, FreeType 2.14 (zui-stress/rendering-2026-12-24/ft.py): pixels, "x", "H".
    const theirs = [_][3]f32{
        .{ 10, 6, 8 },   .{ 11, 6, 8 },   .{ 12, 7, 9 },   .{ 13, 7, 9 },   .{ 14, 8, 11 },  .{ 15, 8, 11 },  .{ 16, 9, 12 },
        .{ 17, 10, 13 }, .{ 18, 10, 13 }, .{ 20, 11, 14 }, .{ 22, 12, 16 }, .{ 24, 13, 17 }, .{ 28, 16, 21 }, .{ 32, 18, 24 },
    };
    const font: Font = try .init(@embedFile("inter_medium"));
    var d: Drawn = .{};
    for (theirs) |t| for ("xH", t[1..]) |code, tall| {
        _ = try d.of(&font, code, t[0], 0, .{});
        errdefer std.debug.print("{c} at {d}: {d}, not {d}\n", .{ code, t[0], Drawn.base - d.top(), tall });
        try testing.expectEqual(tall, @as(f32, @floatFromInt(Drawn.base - d.top())));
    };
}

test "fitting fades out, and big letters are the font's own, to the bit" {
    const font: Font = try .init(@embedFile("inter_medium"));
    var a: Drawn = .{};
    var b: Drawn = .{};
    try testing.expectEqual(@as(f32, 1), Grid.strength(14));
    try testing.expectEqual(@as(f32, 0), Grid.strength(Grid.none_from));
    try testing.expectEqual(@as(f32, 0), Grid.strength(std.math.nan(f32)));
    for ("aeStg") |code| {
        _ = try a.of(&font, code, Grid.none_from, 0.25, .{});
        _ = try b.of(&font, code, Grid.none_from, 0.25, .off);
        try testing.expectEqualSlices(f32, &b.mask, &a.mask);
        // Growing by a sixteenth, nothing jumps once the fading has begun.
        var px: f32 = Grid.none_from;
        while (px > 60) : (px -= 1.0 / 16.0) {
            const was = try a.of(&font, code, px, 0, .{});
            const now = try b.of(&font, code, px - 1.0 / 16.0, 0, .{});
            for ([_]f32{ 0, 0.3, 0.55, 0.75 }) |h| try testing.expectApproxEqAbs(was.up.at(h * px), now.up.at(h * (px - 1.0 / 16.0)), 0.45);
        }
    }
}

test "a letter keeps its weight and its place across" {
    const font: Font = try .init(@embedFile("inter_medium"));
    var a: Drawn = .{};
    var b: Drawn = .{};
    var px: f32 = 11;
    while (px <= 32) : (px += 0.75) {
        var fitted: f32 = 0;
        var own: f32 = 0;
        for ("Hamburgefonstiv") |code| {
            const w = try a.of(&font, code, px, 0.5, .{});
            _ = try b.of(&font, code, px, 0.5, .off);
            fitted += a.total();
            own += b.total();
            var x: f32 = -2;
            while (x < px) : (x += 0.3) try testing.expect(@abs(w.across.at(x) - x) <= 0.25 + 1e-4);
            x = -8;
            while (x < px) : (x += 0.3) try testing.expect(@abs(w.up.at(x) - x) <= 1.4);
        }
        // Heights go to the nearest pixel, so the smallest words may be a tenth heavier or lighter.
        try testing.expectApproxEqRel(own, fitted, @as(f32, if (px < 16) 0.12 else 0.07));
    }
}

/// A rectangle, the way round TrueType draws ink, or the other.
fn block(o: *Outline, x0: f32, y0: f32, x1: f32, y1: f32, backwards: bool) void {
    const p = [4][2]f32{ .{ x0, y0 }, .{ x0, y1 }, .{ x1, y1 }, .{ x1, y0 } };
    o.moveTo(p[0][0], p[0][1]);
    for (1..4) |i| {
        const k = if (backwards) 4 - i else i;
        o.lineTo(p[k][0], p[k][1]);
    }
    o.close();
}

test "box-drawing still joins, up, down and across, and its lines are the same in every piece" {
    // As a terminal's font has them: a cell 600 wide, from -270 to 1020.
    const zones: Zones = .{ .em = 1000, .ascent = 1020, .descent = -270 };
    var o: Outline = .{ .gpa = testing.allocator };
    defer o.deinit();
    var px: f32 = 9;
    while (px < 40) : (px += 0.5) for ([_]f32{ 0, 0.25, 0.5, 0.75 }) |phase| {
        const s = px / 1000;
        var levels: [4]Warps = undefined;
        for (&levels, 0..) |*w, which| {
            o.reset();
            if (which != 1) block(&o, 0, 330, 600, 405, false); // ─ ┼ ├, and a bar under a block
            if (which == 1 or which == 2) block(&o, 262, -270, 338, 1020, false); // │ ┼
            if (which == 3) block(&o, 0, 375, 600, 1020, false); // ▀
            w.* = (Grid{}).warps(&zones, &o, s, phase, 600);
        }
        // The level line, alone and in the cross.
        for ([_]f32{ 330, 405 }) |y| try testing.expectApproxEqAbs(levels[0].up.at(y * s), levels[2].up.at(y * s), 1e-3);
        // The upright one too.
        for ([_]f32{ 262, 338 }) |x| try testing.expectApproxEqAbs(levels[1].across.at(x * s), levels[2].across.at(x * s), 1e-3);
        // And the ends of all stay where the next cell begins.
        for ([_]usize{ 0, 2, 3 }) |i| {
            for ([_]f32{ 0, 600 }) |x| try testing.expectApproxEqAbs(x * s, levels[i].across.at(x * s), 1e-3);
        }
        for (levels[1..]) |*w| try testing.expectApproxEqAbs(1020 * s, w.up.at(1020 * s), 1e-3);
        for (levels[1..3]) |*w| try testing.expectApproxEqAbs(-270 * s, w.up.at(-270 * s), 1e-3);
    };
}

test "an outline drawn the other way round is fitted the same" {
    const zones: Zones = .{ .em = 1000 };
    var o: Outline = .{ .gpa = testing.allocator };
    defer o.deinit();
    var both: [2]Warps = undefined;
    for (&both, [_]bool{ false, true }) |*w, backwards| {
        o.reset();
        block(&o, 100, 0, 180, 700, backwards);
        block(&o, 180, 310, 500, 390, backwards);
        w.* = (Grid{}).warps(&zones, &o, 0.0137, 0.25, 600);
    }
    try testing.expect(both[0].up.n > 2 and both[0].across.n == 2);
    var v: f32 = -3;
    while (v < 12) : (v += 0.17) {
        try testing.expectApproxEqAbs(both[0].up.at(v), both[1].up.at(v), 1e-3);
        try testing.expectApproxEqAbs(both[0].across.at(v), both[1].across.at(v), 1e-3);
    }
}

test "whatever an outline holds, a warp rises, stays near, and doesn't trip" {
    var prng: std.Random.DefaultPrng = .init(24);
    const r = prng.random();
    var o: Outline = .{ .gpa = testing.allocator };
    defer o.deinit();
    for (0..3000) |round| {
        o.reset();
        const wild = round % 7 == 0;
        for (0..r.intRangeAtMost(usize, 1, 20)) |_| {
            var p: [4]f32 = undefined;
            for (&p) |*v| v.* = if (wild and r.uintLessThan(u8, 5) == 0)
                ([_]f32{ std.math.nan(f32), std.math.inf(f32), -std.math.inf(f32), 3e38, -3e38, 1e-40 })[r.uintLessThan(usize, 6)]
            else
                @floatFromInt(r.intRangeAtMost(i32, -300, 1100));
            // Many at the same few heights, as in letters.
            if (r.boolean()) p[3] = @floatFromInt(r.intRangeAtMost(i32, -1, 5) * 160);
            switch (r.uintLessThan(u8, 6)) {
                0 => o.moveTo(p[0], p[1]),
                1, 2 => o.lineTo(p[2], if (r.boolean()) o.pen[1] else p[3]),
                3, 4 => o.quadTo(p[0], p[1], p[2], p[3]),
                else => o.close(),
            }
        }
        var zones: Zones = .{ .em = 1000, .ascent = 950, .descent = -250, .n = 3 };
        zones.list[0..3].* = .{ .{ .flat = 530, .round = 541, .top = true }, .{ .flat = 720, .round = 731, .top = true }, .{ .flat = 0, .round = -11, .top = false } };
        const per = r.float(f32) * 0.08;
        const w = (Grid{ .sideways = r.float(f32) }).warps(&zones, &o, per, @as(f32, @floatFromInt(r.uintLessThan(u8, 4))) / 4, 600);
        if (wild) continue;
        for ([_]*const Warp{ &w.up, &w.across }, [_]f32{ 1.6, 0.5001 }) |warp, most| {
            var before: f32 = -std.math.inf(f32);
            var v: f32 = -40;
            while (v < 90) : (v += 0.37) {
                const at = warp.at(v);
                try testing.expect(at >= before - 1e-4);
                try testing.expect(@abs(at - v) <= most);
                before = at;
            }
        }
    }
}
