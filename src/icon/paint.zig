//! Paints a `Drawing` (svg.zig) at a size in device pixels.
//!
//! **How it stays true.** Others paint one shape after the other, each with soft edges. Where two shapes meet, the soft edges lie
//! over each other and what is behind them shines through: a faint line where the file has none. Here the whole icon is painted 4
//! times as fine each way, and only then each 4 × 4 pixels become one. So a pixel holds what the drawing has there, and such a
//! line is a quarter as strong at most. It costs a few more steps, once: an icon is painted when its size is new, and kept.
//!
//! **How it gets sharp.** Long straight edges are moved onto the lines between pixels first (fit.zig, `Options.sharp`).

const std = @import("std");
const draw = @import("draw");
const shape = @import("shape.zig");
const svg = @import("svg.zig");
const fit = @import("fit.zig");
const Work = @import("work.zig").Work;

const Color = draw.Color;
const Matrix = shape.Matrix;
const Point = shape.Point;
const Box = shape.Box;
const Drawing = svg.Drawing;
/// Red, green, blue and alpha, 0 to 1, the colours multiplied by the alpha.
const Px = @Vector(4, f32);

/// Colours of the desktop for the icons of KDE, which name what each part is for instead of a colour.
pub const Scheme = struct {
    text: Color,
    background: Color,
    /// What is picked, and the accent.
    highlight: Color,
    positive: ?Color = null,
    neutral: ?Color = null,
    negative: ?Color = null,

    fn of(s: *const Scheme, d: *const Drawing, i: u32) ?Color {
        var all = std.mem.tokenizeAny(u8, d.get(i, .class) orelse return null, " \t\r\n");
        while (all.next()) |name| {
            const what = std.mem.cutPrefix(u8, name, "ColorScheme-") orelse continue;
            const known = [_]struct { []const u8, ?Color }{
                .{ "Text", s.text },             .{ "ViewText", s.text },             .{ "ButtonText", s.text },
                .{ "Background", s.background }, .{ "ViewBackground", s.background }, .{ "ButtonBackground", s.background },
                .{ "Highlight", s.highlight },   .{ "Accent", s.highlight },          .{ "ViewHover", s.highlight },
                .{ "ButtonHover", s.highlight }, .{ "ViewFocus", s.highlight },       .{ "ButtonFocus", s.highlight },
                .{ "PositiveText", s.positive }, .{ "NeutralText", s.neutral },       .{ "NegativeText", s.negative },
            };
            for (known) |k| if (std.mem.eql(u8, k[0], what)) return k[1];
        }
        return null;
    }
};

/// How an icon is painted.
pub const Options = struct {
    /// What the file means by `currentColor`, if it says no colour itself.
    color: Color = .black,
    /// For an icon whose parts have names of KDE's: their colours, instead of those in the file.
    scheme: ?Scheme = null,
    /// For a symbol (`…-symbolic`): all of it in this colour, as solid as the file has it.
    ink: ?Color = null,
    /// Moves long straight edges onto the lines between pixels (fit.zig). Off: exactly where the file has them.
    sharp: bool = true,
};

/// What can go wrong: no memory, or a drawing that takes longer than any icon.
pub const Error = error{ OutOfMemory, TooMuch };

/// The largest side of a picture.
pub const most_side = 4096;
const most_deep = 48;

/// Paints `d` into `out`, `width` × `height` pixels of ARGB with the colours multiplied by the alpha: what `draw.list.Image` takes. As
/// large as fits, in the middle, and nothing around it. `gpa` is for the work: nothing of it stays.
pub fn paint(gpa: std.mem.Allocator, d: *const Drawing, out: []u32, width: u32, height: u32, options: Options) Error!void {
    if (width > most_side or height > most_side) return error.TooMuch;
    var work: Work = .{ .left = budget(width, height) };
    return within(gpa, d, out, width, height, options, &work);
}

/// What an icon of this size may cost: twice what the dearest of 5,288 real ones does at 512 pixels (Akonadi's, 2 January 2027), and seven
/// times at 64. So a file made to be slow holds an app up for a quarter of a second at the sizes of a list, and three seconds at 512.
fn budget(width: u32, height: u32) u64 {
    const fine = fineness(@max(width, height));
    return @max(@as(u64, 2000) * width * height * fine * fine, 1 << 27);
}

/// How many times as fine it is painted. Where a pixel is small beside the whole, seams are as thin, and painting more would only
/// take longer.
fn fineness(side: u32) u32 {
    return if (side <= 32) 4 else if (side <= 512) 2 else 1;
}

fn within(gpa: std.mem.Allocator, d: *const Drawing, out: []u32, width: u32, height: u32, options: Options, work: *Work) Error!void {
    std.debug.assert(out.len >= @as(usize, width) * height);
    @memset(out[0 .. @as(usize, width) * height], 0);
    if (width == 0 or height == 0) return;
    const side = @max(width, height);
    const fine = fineness(side);
    var p: Painter = .{ .gpa = gpa, .d = d, .w = width * fine, .h = height * fine, .fine = fine, .work = work, .options = options, .cover = .{ .gpa = gpa }, .outline = .{ .gpa = gpa } };
    defer p.cover.deinit();
    defer p.outline.deinit();
    const whole = if (fine == 1) out[0 .. @as(usize, width) * height] else try p.layer();
    defer if (fine > 1) gpa.free(whole);
    const m = viewport(d.get(0, .preserveAspectRatio), d.view, .{ 0, 0, @floatFromInt(p.w), @floatFromInt(p.h) });
    p.root = m;
    var fits: [2]fit.Axis = .{ .{ .gpa = gpa }, .{ .gpa = gpa } };
    defer for (&fits) |*f| f.deinit();
    // In a large one a row of half covered pixels is no longer seen.
    if (options.sharp and side <= 256) {
        p.looks = &fits;
        try p.inside(0, .{ .m = m, .style = p.inherit(.{}, 0), .into = &.{} });
        p.looks = null;
        p.things = 0;
        fits[0].solve(@floatFromInt(width));
        fits[1].solve(@floatFromInt(height));
        if (fits[0].len + fits[1].len > 0) p.cover.fit = .{ .x = &fits[0], .y = &fits[1], .fine = @floatFromInt(fine) };
    }
    try p.inside(0, .{ .m = m, .style = p.inherit(.{}, 0), .into = whole });
    if (fine > 1) gather(whole, p.w, out, width, height, fine);
    if (options.ink) |ink| for (out[0 .. @as(usize, width) * height]) |*v| {
        v.* = ink.premultiplied().scale(@intCast(v.* >> 24)).pixel();
    };
}

/// Each `fine` × `fine` pixels become one: their mean.
fn gather(from: []const u32, from_w: u32, to: []u32, w: u32, h: u32, fine: u32) void {
    const half = fine * fine / 2;
    for (0..h) |y| for (to[y * w ..][0..w], 0..) |*v, x| {
        var sum: @Vector(4, u32) = @splat(half);
        for (0..fine) |j| for (from[(y * fine + j) * from_w + x * fine ..][0..fine]) |px| {
            const four: [4]u8 = @bitCast(px);
            sum += @as(@Vector(4, u32), four);
        };
        const four: [4]u8 = @as(@Vector(4, u8), @intCast(sum / @as(@Vector(4, u32), @splat(fine * fine))));
        v.* = @bitCast(four);
    };
}

/// Takes the part `view` of the plane into `into`, as `how` says.
fn viewport(how: ?[]const u8, view: [4]f32, into: [4]f32) Matrix {
    var x: f64 = into[2] / view[2];
    var y: f64 = into[3] / view[3];
    var at: [2]f64 = .{ 0.5, 0.5 };
    var words = std.mem.tokenizeScalar(u8, how orelse "", ' ');
    while (words.next()) |word| {
        if (std.mem.eql(u8, word, "none")) return .{ .a = x, .d = y, .e = into[0] - view[0] * x, .f = into[1] - view[1] * y };
        if (std.mem.startsWith(u8, word, "xMin")) at[0] = 0;
        if (std.mem.startsWith(u8, word, "xMax")) at[0] = 1;
        if (std.mem.endsWith(u8, word, "YMin")) at[1] = 0;
        if (std.mem.endsWith(u8, word, "YMax")) at[1] = 1;
    }
    const k = if (how != null and std.mem.find(u8, how.?, "slice") != null) @max(x, y) else @min(x, y);
    x = into[0] + (into[2] - view[2] * k) * at[0] - view[0] * k;
    y = into[1] + (into[3] - view[3] * k) * at[1] - view[1] * k;
    return .{ .a = k, .d = k, .e = x, .f = y };
}

/// What something is painted with.
const Ink = union(enum) {
    none,
    color: Color,
    /// The colour of the thing itself, or of what it is in.
    current,
    /// A gradient, and what to do without it.
    from: struct { node: u32 },
};

/// What a thing in the file takes over from what it is in.
const Style = struct {
    color: ?Color = null,
    fill: Ink = .{ .color = .black },
    stroke: Ink = .none,
    fill_opacity: f32 = 1,
    stroke_opacity: f32 = 1,
    rule: shape.Cover.Rule = .any,
    clip_rule: shape.Cover.Rule = .any,
    line: shape.Stroke = .{},
    dashes: []const u8 = "",
    visible: bool = true,
    stroke_first: bool = false,
};

const State = struct {
    m: Matrix,
    style: Style,
    into: []u32,
    /// How much of each pixel can be painted on. Null: all.
    clip: ?[]const u8 = null,
    /// Only the shape counts: it is drawn for a clip.
    only_shape: bool = false,
    deep: u8 = 0,
    /// How much of it is seen, for what only looks.
    seen: f32 = 1,

    fn with(s: State, m: Matrix, style: Style) State {
        var n = s;
        n.m = m;
        n.style = style;
        n.deep += 1;
        return n;
    }
};

const Painter = struct {
    gpa: std.mem.Allocator,
    d: *const Drawing,
    w: u32,
    h: u32,
    fine: u32,
    options: Options,
    cover: shape.Cover,
    outline: shape.Outline,
    root: Matrix = .{},
    /// How many things were painted, to tell whether one was.
    things: u32 = 0,
    /// What it may still cost: a file made to be slow ends here.
    work: *Work,
    /// While the icon is only looked through: where its edges are noted.
    looks: ?*[2]fit.Axis = null,

    fn layer(p: *Painter) Error![]u32 {
        // It is emptied, and later gone through once.
        try p.work.spend(@as(u64, 2) * p.w * p.h);
        const l = try p.gpa.alloc(u32, @as(usize, p.w) * p.h);
        @memset(l, 0);
        return l;
    }

    /// Pays for reading what is said about the thing `i`.
    fn visit(p: *Painter, i: u32) Error!void {
        try p.work.spend(200 + 2 * @as(u64, p.d.nodes[i].bytes));
    }

    // ── what a thing says about its look ─────────────────────────────────────────────────────────

    fn inherit(p: *const Painter, from: Style, i: u32) Style {
        const d = p.d;
        var s = from;
        if (d.get(i, .color)) |v| {
            if (svg.colorOf(v)) |c| s.color = c;
        }
        if (p.options.scheme) |*scheme| if (scheme.of(d, i)) |c| {
            s.color = c;
        };
        if (d.get(i, .fill)) |v| s.fill = p.inkOf(v, from.fill);
        if (d.get(i, .stroke)) |v| s.stroke = p.inkOf(v, from.stroke);
        if (d.get(i, .@"fill-opacity")) |v| s.fill_opacity = svg.part(v) orelse s.fill_opacity;
        if (d.get(i, .@"stroke-opacity")) |v| s.stroke_opacity = svg.part(v) orelse s.stroke_opacity;
        if (d.get(i, .@"fill-rule")) |v| s.rule = ruleOf(v, s.rule);
        if (d.get(i, .@"clip-rule")) |v| s.clip_rule = ruleOf(v, s.clip_rule);
        if (d.length(i, .@"stroke-width", d.view[2])) |v| s.line.width = @max(v, 0);
        if (d.get(i, .@"stroke-linecap")) |v| s.line.cap = std.meta.stringToEnum(@FieldType(shape.Stroke, "cap"), v) orelse s.line.cap;
        if (d.get(i, .@"stroke-linejoin")) |v| s.line.join = std.meta.stringToEnum(@FieldType(shape.Stroke, "join"), v) orelse s.line.join;
        if (d.length(i, .@"stroke-miterlimit", 1)) |v| s.line.miter = @max(v, 1);
        if (d.get(i, .@"stroke-dasharray")) |v| s.dashes = if (std.mem.eql(u8, v, "inherit")) s.dashes else v;
        if (d.length(i, .@"stroke-dashoffset", d.view[2])) |v| s.line.offset = v;
        if (d.get(i, .visibility)) |v| s.visible = std.mem.eql(u8, v, "visible") or (std.mem.eql(u8, v, "inherit") and s.visible);
        if (d.get(i, .@"paint-order")) |v| {
            const stroke = std.mem.find(u8, v, "stroke") orelse v.len;
            s.stroke_first = stroke < (std.mem.find(u8, v, "fill") orelse v.len);
        }
        return s;
    }

    fn ruleOf(v: []const u8, was: shape.Cover.Rule) shape.Cover.Rule {
        return if (std.mem.eql(u8, v, "evenodd")) .odd else if (std.mem.eql(u8, v, "nonzero")) .any else was;
    }

    fn inkOf(p: *const Painter, v: []const u8, was: Ink) Ink {
        var s = std.mem.trim(u8, v, " \t\r\n");
        while (std.mem.startsWith(u8, s, "url(")) {
            if (p.d.target(s)) |node| switch (p.d.nodes[node].tag) {
                .linearGradient, .radialGradient => return .{ .from = .{ .node = node } },
                else => {},
            };
            const end = std.mem.findScalar(u8, s, ')') orelse return .none;
            // What to do without it.
            s = std.mem.trim(u8, s[end + 1 ..], " \t\r\n");
            if (s.len == 0) return .none;
        }
        if (std.mem.eql(u8, s, "none")) return .none;
        if (std.ascii.eqlIgnoreCase(s, "currentColor")) return .current;
        if (std.mem.eql(u8, s, "inherit")) return was;
        return if (svg.colorOf(s)) |c| .{ .color = c } else was;
    }

    /// The look that the thing `i` has where it stands in the file, whoever points at it.
    fn styleAt(p: *Painter, i: u32) Error!Style {
        var way: [svg.most_deep + 1]u32 = undefined;
        var n: usize = 0;
        var at = i;
        while (true) : (at = p.d.nodes[at].up) {
            try p.visit(at);
            way[n] = at;
            n += 1;
            if (at == 0) break;
        }
        var s: Style = .{};
        while (n > 0) {
            n -= 1;
            s = p.inherit(s, way[n]);
        }
        return s;
    }

    // ── the tree ─────────────────────────────────────────────────────────────────────────────────

    /// Everything in the thing `i`.
    fn inside(p: *Painter, i: u32, s: State) Error!void {
        const end = p.d.nodes[i].end;
        var c = i + 1;
        while (c < end) : (c = p.d.nodes[c].end) {
            const before = p.things;
            try p.thing(c, s);
            if (p.d.nodes[i].tag == .@"switch" and p.things > before) return;
        }
    }

    fn thing(p: *Painter, i: u32, s: State) Error!void {
        const d = p.d;
        const tag = d.nodes[i].tag;
        try p.work.spend(1);
        switch (tag) {
            .svg, .g, .a, .@"switch", .use, .path, .rect, .circle, .ellipse, .line, .polyline, .polygon, .image => {},
            else => return,
        }
        try p.visit(i);
        if (d.get(i, .display)) |v| if (std.mem.eql(u8, v, "none")) return;
        if (s.deep >= most_deep) return;
        p.things += 1;
        const style = p.inherit(s.style, i);
        const m = if (d.get(i, .transform)) |t| s.m.of(svg.matrixOf(t)) else s.m;
        if (m.back() == null) return;
        var opacity: f32 = if (s.only_shape) 1 else if (d.get(i, .opacity)) |v| svg.part(v) orelse 1 else 1;
        if (opacity == 0) return;
        const clip = p.pointed(i, .@"clip-path", .clipPath);
        const mask = if (s.only_shape) null else p.pointed(i, .mask, .mask);
        const filter = if (s.only_shape) null else p.pointed(i, .filter, .filter);
        const mode = if (s.only_shape) .normal else if (d.get(i, .@"mix-blend-mode")) |v| std.meta.stringToEnum(Mode, v) orelse .normal else .normal;

        var now = s.with(m, style);
        if (p.looks != null) {
            now.seen *= opacity;
            if (clip) |c| try p.inside(c, .{ .m = m, .style = try p.styleAt(c), .into = &.{}, .only_shape = true, .deep = s.deep + 1, .seen = now.seen / 2 });
            return p.draws(i, now, 1);
        }
        var mine: ?[]u8 = null;
        defer if (mine) |c| p.gpa.free(c);
        if (clip) |c| {
            mine = try p.clipFrom(c, i, m, s.clip, s.deep);
            now.clip = mine;
        }
        const one = switch (tag) {
            .path, .rect, .circle, .ellipse, .line, .polyline, .polygon => style.fill == .none or style.stroke == .none or !(style.line.width > 0),
            .image => true,
            else => false,
        };
        if (mask == null and filter == null and mode == .normal and (opacity == 1 or one)) return p.draws(i, now, opacity);

        // On a sheet of its own first, without the clip: what makes it soft must come before what cuts it.
        const sheet = try p.layer();
        defer p.gpa.free(sheet);
        var on = now;
        on.into = sheet;
        on.clip = null;
        try p.draws(i, on, 1);
        if (filter) |f| {
            p.filtered(f, i, m, sheet) catch |e| switch (e) {
                // What it does isn't known here: the thing itself is better than nothing.
                error.Unknown => {},
                else => |known| return known,
            };
        }
        if (mask) |k| {
            const hides = try p.layer();
            defer p.gpa.free(hides);
            var at = m;
            if (d.get(k, .maskContentUnits)) |u| if (std.mem.eql(u8, u, "objectBoundingBox")) {
                at = m.of(boxMatrix(try p.boxOf(i, .{}, 0)) orelse return);
            };
            try p.inside(k, .{ .m = at, .style = try p.styleAt(k), .into = hides, .deep = s.deep + 1 });
            const by_alpha = if (d.get(k, .@"mask-type")) |t| std.mem.eql(u8, t, "alpha") else false;
            const area = try p.region(k, .maskUnits, i, m);
            for (sheet, hides, 0..) |*v, h, n| if (v.* != 0) {
                const q = toPx(h);
                const light = if (by_alpha) q[3] else 0.2125 * q[0] + 0.7154 * q[1] + 0.0721 * q[2];
                v.* = if (area.holds(n, p.w)) fromPx(toPx(v.*) * @as(Px, @splat(light))) else 0;
            };
        }
        opacity = std.math.clamp(opacity, 0, 1);
        for (s.into, sheet, 0..) |*to, v, n| if (v != 0) {
            var c = toPx(v);
            const k = opacity * if (now.clip) |cl| @as(f32, @floatFromInt(cl[n])) / 255 else 1;
            if (k == 0) continue;
            c *= @splat(k);
            to.* = fromPx(if (mode == .normal) over(c, toPx(to.*)) else mode.blend(c, toPx(to.*)));
        };
    }

    fn pointed(p: *const Painter, i: u32, key: svg.Key, tag: svg.Tag) ?u32 {
        const t = p.d.target(p.d.get(i, key) orelse return null) orelse return null;
        return if (p.d.nodes[t].tag == tag) t else null;
    }

    fn draws(p: *Painter, i: u32, s: State, opacity: f32) Error!void {
        const d = p.d;
        switch (d.nodes[i].tag) {
            .g, .a, .@"switch" => try p.inside(i, s),
            .svg => try p.inside(i, s.with(s.m.of(p.placed(i, null)), s.style)),
            .use => {
                const t = d.target(d.get(i, .href) orelse return) orelse return;
                // Not one that holds this one: it would never end. `deep` stops longer rounds.
                if (t <= i and i < d.nodes[t].end) return;
                const m = s.m.of(.{ .e = d.length(i, .x, d.view[2]) orelse 0, .f = d.length(i, .y, d.view[3]) orelse 0 });
                switch (d.nodes[t].tag) {
                    .symbol, .svg => {
                        try p.visit(t);
                        try p.inside(t, s.with(m.of(p.placed(t, i)), p.inherit(s.style, t)));
                    },
                    else => try p.thing(t, s.with(m, s.style)),
                }
            },
            .image => if (s.style.visible) try p.picture(i, s, opacity),
            else => if (s.style.visible) try p.shapeOf(i, s, opacity),
        }
    }

    /// Where the inside of an `svg` or a `symbol` goes. `by` is the `use` that points at it.
    fn placed(p: *const Painter, i: u32, by: ?u32) Matrix {
        const d = p.d;
        const full = d.view;
        const w = (if (by) |u| d.length(u, .width, full[2]) else null) orelse d.length(i, .width, full[2]) orelse full[2];
        const h = (if (by) |u| d.length(u, .height, full[3]) else null) orelse d.length(i, .height, full[3]) orelse full[3];
        const x = if (by == null) d.length(i, .x, full[2]) orelse 0 else 0;
        const y = if (by == null) d.length(i, .y, full[3]) orelse 0 else 0;
        var v: [4]f32 = undefined;
        if (d.get(i, .viewBox)) |s| if (svg.numbers(s, &v) == 4 and v[2] > 0 and v[3] > 0) return viewport(d.get(i, .preserveAspectRatio), v, .{ x, y, w, h });
        return .{ .e = x, .f = y };
    }

    // ── shapes ───────────────────────────────────────────────────────────────────────────────────

    /// Puts the outline of the thing `i` into `p.outline`. False when it has none.
    fn trace(p: *Painter, i: u32, m: Matrix) Error!bool {
        const d = p.d;
        const o = &p.outline;
        // Within a 30th of a device pixel.
        const px = m.most();
        o.clear(if (px > 0) 0.03 * @as(f32, @floatFromInt(p.fine)) / px else 1);
        const w = d.view[2];
        const h = d.view[3];
        switch (d.nodes[i].tag) {
            .path => {
                const words = d.get(i, .d) orelse return false;
                try p.work.spend(4 * @as(u64, words.len));
                draw.pen.svg(o, words) catch {};
            },
            .rect => {
                const rw = d.length(i, .width, w) orelse 0;
                const rh = d.length(i, .height, h) orelse 0;
                if (!(rw > 0 and rh > 0)) return false;
                const rx = d.length(i, .rx, w);
                const ry = d.length(i, .ry, h);
                o.rect(d.length(i, .x, w) orelse 0, d.length(i, .y, h) orelse 0, rw, rh, .{ @max(rx orelse ry orelse 0, 0), @max(ry orelse rx orelse 0, 0) });
            },
            .circle, .ellipse => {
                const r = d.length(i, .r, @sqrt((w * w + h * h) / 2));
                const rx = (if (d.nodes[i].tag == .circle) r else d.length(i, .rx, w)) orelse 0;
                const ry = (if (d.nodes[i].tag == .circle) r else d.length(i, .ry, h)) orelse 0;
                if (!(rx > 0 and ry > 0)) return false;
                o.ellipse(.{ d.length(i, .cx, w) orelse 0, d.length(i, .cy, h) orelse 0 }, .{ rx, ry });
            },
            .line => {
                o.moveTo(.{ d.length(i, .x1, w) orelse 0, d.length(i, .y1, h) orelse 0 });
                o.lineTo(.{ d.length(i, .x2, w) orelse 0, d.length(i, .y2, h) orelse 0 });
            },
            .polyline, .polygon => |tag| {
                const words = d.get(i, .points) orelse return false;
                try p.work.spend(4 * @as(u64, words.len));
                var r: draw.pen.Reader = .{ .d = words };
                var first = true;
                while (true) {
                    const x = r.number() catch break;
                    const y = r.number() catch break;
                    if (first) o.moveTo(.{ x, y }) else o.lineTo(.{ x, y });
                    first = false;
                }
                if (tag == .polygon and !first) o.close();
            },
            else => return false,
        }
        try o.done();
        try p.work.spend(8 * o.points.items.len);
        return o.points.items.len > 0;
    }

    fn shapeOf(p: *Painter, i: u32, s: State, opacity: f32) Error!void {
        if (!try p.trace(i, s.m)) return;
        const st = &s.style;
        if (s.only_shape) return p.covered(.fill, st.clip_rule, s, .{ .color = .white }, 1, .{});
        const box = p.outline.box();
        if (st.stroke_first) try p.stroked(i, s, opacity, box);
        try p.covered(.fill, st.rule, s, st.fill, st.fill_opacity * opacity, box);
        if (!st.stroke_first) try p.stroked(i, s, opacity, box);
    }

    fn stroked(p: *Painter, i: u32, s: State, opacity: f32, box: Box) Error!void {
        if (s.style.stroke == .none or !(s.style.line.width > 0)) return;
        var t = s;
        if (p.d.get(i, .@"vector-effect")) |v| if (std.mem.eql(u8, v, "non-scaling-stroke")) {
            t.style.line.width *= @as(f32, @floatFromInt(p.fine)) / @max(s.m.scale(), 1e-6);
        };
        var dashes: [32]f32 = undefined;
        const n = svg.numbers(t.style.dashes, &dashes);
        for (dashes[0..n]) |v| if (v < 0) {
            t.style.line.dashes = &.{};
            return p.covered(.stroke, .any, t, t.style.stroke, t.style.stroke_opacity * opacity, box);
        };
        t.style.line.dashes = dashes[0..n];
        try p.covered(.stroke, .any, t, t.style.stroke, t.style.stroke_opacity * opacity, box);
    }

    fn covered(p: *Painter, what: enum { fill, stroke }, rule: shape.Cover.Rule, s: State, ink: Ink, opacity: f32, box: Box) Error!void {
        if (opacity == 0) return;
        if (p.looks) |axes| return p.note(axes, if (what == .stroke) s.style.line.width / 2 else 0, s.m, s.seen * opacity * switch (ink) {
            .none => return,
            .color => |c| c.a,
            else => 1,
        });
        var brush: Brush = .{ .p = p, .s = &s, .how = switch (ink) {
            .none => return,
            .color => |c| .{ .plain = .{ .color = fromPx(pxOf(c, opacity)) } },
            .current => .{ .plain = .{ .color = fromPx(pxOf(s.style.color orelse p.options.color, opacity)) } },
            .from => |g| try p.gradient(g.node, s.m, opacity, box) orelse return,
        } };
        defer if (brush.how == .gradient) p.gpa.free(brush.how.gradient.steps);
        const c = &p.cover;
        c.clear(s.m);
        switch (what) {
            .fill => c.fill(&p.outline),
            .stroke => c.stroke(&p.outline, s.style.line),
        }
        try p.runs(rule, &brush);
    }

    /// Notes where the outline runs along the pixels, `r` to both sides of it.
    fn note(p: *Painter, axes: *[2]fit.Axis, r: f32, m: Matrix, weight: f32) Error!void {
        if (weight < 0.02) return;
        const o = &p.outline;
        const k = 1 / @as(f32, @floatFromInt(p.fine));
        const wide = [2]f32{ r * narrow(@sqrt(m.a * m.a + m.c * m.c)) * k, r * narrow(@sqrt(m.b * m.b + m.d * m.d)) * k };
        for (o.parts.items) |part| {
            const points = o.points.items[part.from..][0..part.len];
            const bends = o.bends.items[part.from..][0..part.len];
            if (points.len < 2) continue;
            try p.work.spend(4 * points.len);
            // Which way round it goes says on which side of an edge the shape is.
            var around: f32 = 0;
            if (r == 0) {
                var from = m.at(points[points.len - 1]);
                for (points) |q| {
                    const to = m.at(q);
                    around += from[0] * to[1] - from[1] * to[0];
                    from = to;
                }
            }
            const n = if (part.closed or r == 0) points.len else points.len - 1;
            for (0..n) |i| {
                const j = (i + 1) % points.len;
                const a = m.at(points[i]);
                const b = m.at(points[j]);
                inline for (0..2) |x| {
                    const other = 1 - x;
                    const at_a = a[x] * k;
                    const at_b = b[x] * k;
                    if (!bends[i] and !bends[j]) {
                        const long = @abs(b[other] - a[other]) * k;
                        if (@abs(at_a - at_b) < 0.02 and long > 0.5) {
                            if (r > 0) {
                                try axes[x].add(at_a - wide[x], long * weight, .begins);
                                try axes[x].add(at_a + wide[x], long * weight, .ends);
                            } else {
                                const on = (b[other] > a[other]) == (around > 0);
                                try axes[x].add(at_a, long * weight, if (on == (x == 0)) .ends else .begins);
                            }
                        }
                    }
                }
            }
            // What is round all the way, or nearly.
            var curved: usize = 0;
            for (bends) |v| curved += @intFromBool(v);
            if (!part.closed or 2 * curved < points.len or points.len < 6) continue;
            var b: Box = .{};
            for (points) |q| b.add(m.at(q));
            try axes[0].round(.{ .from = b.x0 * k - wide[0], .to = b.x1 * k + wide[0], .weight = (b.y1 - b.y0) * k * weight / 4 });
            try axes[1].round(.{ .from = b.y0 * k - wide[1], .to = b.y1 * k + wide[1], .weight = (b.x1 - b.x0) * k * weight / 4 });
        }
    }

    fn runs(p: *Painter, rule: shape.Cover.Rule, brush: *Brush) Error!void {
        const cuts = @max(16 / p.fine, 4);
        // To make them and to put them in order, and then each time a row comes past one.
        try p.work.spend(64 * p.cover.edges.items.len + 4 * p.cover.steps(p.h, cuts));
        try p.cover.rows(rule, p.w, p.h, cuts, brush, Brush.put);
        try p.work.spend(brush.touched);
    }

    const Brush = struct {
        p: *Painter,
        s: *const State,
        how: How,
        touched: u64 = 0,

        fn put(b: *Brush, y: u32, x: u32, cover: []const f32) void {
            b.touched += cover.len;
            switch (b.how) {
                inline else => |*how| b.lay(how, y, x, cover),
            }
        }

        /// Eight pixels at a time: most of an icon is the inside of something, all covered and seen through nowhere.
        fn lay(b: *Brush, how: anytype, y: u32, x: u32, cover: []const f32) void {
            const at = @as(usize, y) * b.p.w + x;
            const to = b.s.into[at..][0..cover.len];
            const clip = if (b.s.clip) |c| c[at..][0..cover.len] else null;
            var i: usize = 0;
            while (i < to.len) : (i += 8) {
                const n = @min(8, to.len - i);
                var k: Eight = @splat(0);
                if (n == 8) k = cover[i..][0..8].* else for (0..n) |j| {
                    k = put8(k, j, cover[i + j]);
                }
                if (clip) |c| {
                    var v: @Vector(8, u8) = @splat(0);
                    if (n == 8) v = c[i..][0..8].* else for (0..n) |j| {
                        v = put8(v, j, c[i + j]);
                    }
                    k *= @as(Eight, @floatFromInt(v)) * @as(Eight, @splat(1.0 / 255.0));
                }
                const parts: @Vector(8, u32) = @intFromFloat(k * @as(Eight, @splat(255)) + @as(Eight, @splat(0.5)));
                if (@reduce(.Or, parts) == 0) continue;
                const from = how.eight(@as(f32, @floatFromInt(x + i)) + 0.5, @as(f32, @floatFromInt(y)) + 0.5);
                if (n == 8) {
                    if (@reduce(.Min, parts) == 255 and @reduce(.Min, from) >= 0xff000000) {
                        to[i..][0..8].* = from;
                        continue;
                    }
                    to[i..][0..8].* = blended(from, parts, to[i..][0..8].*);
                } else {
                    var was: [8]u32 = @splat(0);
                    @memcpy(was[0..n], to[i..]);
                    const now: [8]u32 = blended(from, parts, was);
                    @memcpy(to[i..], now[0..n]);
                }
            }
        }

        fn put8(v: anytype, j: usize, x: anytype) @TypeOf(v) {
            var a: [8]@TypeOf(x) = v;
            a[j] = x;
            return a;
        }

        /// `from`, as much of it as `parts` of 255 says, over `to`.
        fn blended(from: @Vector(8, u32), parts: @Vector(8, u32), to: @Vector(8, u32)) @Vector(8, u32) {
            const Wide = @Vector(32, u16);
            const all: Wide = @as(@Vector(32, u8), @bitCast(parts * @as(@Vector(8, u32), @splat(0x01010101))));
            const s = by255(@as(Wide, @as(@Vector(32, u8), @bitCast(from))) * all);
            const s8: @Vector(8, u32) = @bitCast(@as(@Vector(32, u8), @intCast(s)));
            const left: Wide = @as(@Vector(32, u8), @bitCast((@as(@Vector(8, u32), @splat(255)) - (s8 >> @splat(24))) * @as(@Vector(8, u32), @splat(0x01010101))));
            const d = by255(@as(Wide, @as(@Vector(32, u8), @bitCast(to))) * left);
            return @bitCast(@as(@Vector(32, u8), @intCast(s + d)));
        }

        fn by255(v: @Vector(32, u16)) @Vector(32, u16) {
            const t = v + @as(@Vector(32, u16), @splat(128));
            return (t + (t >> @splat(8))) >> @splat(8);
        }
    };

    const Eight = @Vector(8, f32);
    const Plain = struct {
        color: u32,
        fn eight(p: *const Plain, _: f32, _: f32) @Vector(8, u32) {
            return @splat(p.color);
        }
    };

    const How = union(enum) { plain: Plain, gradient: Gradient, picture: Picture };

    // ── gradients ────────────────────────────────────────────────────────────────────────────────

    const Gradient = struct {
        /// From a pixel to where the gradient is easy: along x from 0 to 1, or from the middle out to 1.
        to: [6]f32,
        round: bool,
        /// Where a round one begins, and how big it is there.
        focus: Point = .{ 0, 0 },
        hole: f32 = 0,
        spread: enum { pad, repeat, reflect },
        steps: []const u32,

        fn eight(g: *const Gradient, px: f32, py: f32) @Vector(8, u32) {
            var out: [8]u32 = undefined;
            if (g.round and (g.focus[0] != 0 or g.focus[1] != 0 or g.hole != 0)) {
                for (&out, 0..) |*o, i| o.* = g.at(px + @as(f32, @floatFromInt(i)), py);
                return out;
            }
            const along = @as(Eight, @splat(px)) + Eight{ 0, 1, 2, 3, 4, 5, 6, 7 };
            const x = @as(Eight, @splat(g.to[0])) * along + @as(Eight, @splat(g.to[2] * py + g.to[4]));
            const t = if (!g.round) x else t: {
                const y = @as(Eight, @splat(g.to[1])) * along + @as(Eight, @splat(g.to[3] * py + g.to[5]));
                break :t @sqrt(x * x + y * y);
            };
            const one: Eight = @splat(1);
            const safe = @min(@max(t, @as(Eight, @splat(-1e6))), @as(Eight, @splat(1e6)));
            const u = switch (g.spread) {
                .pad => @min(@max(safe, @as(Eight, @splat(0))), one),
                .repeat => safe - @floor(safe),
                .reflect => one - @abs(safe - @as(Eight, @splat(2)) * @floor(safe * @as(Eight, @splat(0.5))) - one),
            };
            const index: [8]i32 = @as(@Vector(8, i32), @intFromFloat(u * @as(Eight, @splat(@floatFromInt(g.steps.len - 1))) + @as(Eight, @splat(0.5))));
            for (&out, index) |*o, i| o.* = g.steps[@intCast(i)];
            return out;
        }

        fn at(g: *const Gradient, px: f32, py: f32) u32 {
            const x = g.to[0] * px + g.to[2] * py + g.to[4];
            const t = if (!g.round) x else t: {
                const y = g.to[1] * px + g.to[3] * py + g.to[5];
                if (g.focus[0] == 0 and g.focus[1] == 0 and g.hole == 0) break :t @sqrt(x * x + y * y);
                // The circle through this point, of those between the focus and the rim.
                const dx = x - g.focus[0];
                const dy = y - g.focus[1];
                const cx = -g.focus[0];
                const cy = -g.focus[1];
                const dr = 1 - g.hole;
                const a = cx * cx + cy * cy - dr * dr;
                const b = dx * cx + dy * cy + g.hole * dr;
                const c = dx * dx + dy * dy - g.hole * g.hole;
                if (@abs(a) < 1e-6) break :t if (@abs(b) < 1e-9) 0 else c / (2 * b);
                const under = b * b - a * c;
                if (under < 0) return 0;
                const root = @sqrt(under);
                const one = (b + root) / a;
                const two = (b - root) / a;
                const hi = @max(one, two);
                break :t if (g.hole + hi * dr >= 0) hi else @min(one, two);
            };
            if (!(@abs(t) < 1e6)) return g.steps[g.steps.len - 1];
            const u = switch (g.spread) {
                .pad => std.math.clamp(t, 0, 1),
                .repeat => t - @floor(t),
                .reflect => 1 - @abs(@mod(t, 2) - 1),
            };
            return g.steps[@intFromFloat(u * @as(f32, @floatFromInt(g.steps.len - 1)) + 0.5)];
        }
    };

    /// What a gradient says itself, or the one it builds on.
    fn said(p: *const Painter, i: u32, key: svg.Key) ?[]const u8 {
        var at = i;
        for (0..8) |_| {
            if (p.d.get(at, key)) |v| return v;
            at = p.d.target(p.d.get(at, .href) orelse return null) orelse return null;
        }
        return null;
    }

    fn gradient(p: *Painter, i: u32, m: Matrix, opacity: f32, box: Box) Error!?How {
        const d = p.d;
        // All it is asked for below is asked of those it builds on too.
        var base: ?u32 = i;
        for (0..8) |_| {
            try p.visit(base orelse break);
            base = d.target(d.get(base.?, .href) orelse break);
        }
        var stops: std.ArrayList(struct { f32, Color }) = .empty;
        defer stops.deinit(p.gpa);
        var from = i;
        for (0..8) |_| {
            try p.work.spend(d.nodes[from].end - from);
            var c = from + 1;
            while (c < d.nodes[from].end) : (c = d.nodes[c].end) if (d.nodes[c].tag == .stop) {
                try p.visit(c);
                var color: Color = .black;
                if (d.get(c, .@"stop-color")) |v| color = svg.colorOf(v) orelse if (std.ascii.eqlIgnoreCase(v, "currentColor")) (try p.styleAt(c)).color orelse p.options.color else .black;
                if (d.get(c, .@"stop-opacity")) |v| color.a *= svg.part(v) orelse 1;
                const before = if (stops.items.len > 0) stops.items[stops.items.len - 1][0] else 0;
                try stops.append(p.gpa, .{ @max(if (d.get(c, .offset)) |v| svg.part(v) orelse 0 else 0, before), color });
            };
            if (stops.items.len > 0) break;
            from = d.target(d.get(from, .href) orelse return null) orelse return null;
        }
        if (stops.items.len == 0) return null;
        const last = stops.items[stops.items.len - 1][1];
        if (stops.items.len == 1) return .{ .plain = .{ .color = fromPx(pxOf(last, opacity)) } };

        const in_box = if (p.said(i, .gradientUnits)) |u| !std.mem.eql(u8, u, "userSpaceOnUse") else true;
        var to = m;
        if (in_box) to = to.of(boxMatrix(box) orelse return null);
        if (p.said(i, .gradientTransform)) |t| to = to.of(svg.matrixOf(t));
        const w: f32 = if (in_box) 1 else d.view[2];
        const h: f32 = if (in_box) 1 else d.view[3];
        const round = d.nodes[i].tag == .radialGradient;
        var g: Gradient = .{ .to = undefined, .round = round, .spread = .pad, .steps = &.{} };
        if (p.said(i, .spreadMethod)) |v| g.spread = std.meta.stringToEnum(@FieldType(Gradient, "spread"), v) orelse .pad;
        if (round) {
            const r = p.len(i, .r, @sqrt((w * w + h * h) / 2)) orelse w / 2;
            if (!(r > 0)) return .{ .plain = .{ .color = fromPx(pxOf(last, opacity)) } };
            const cx = p.len(i, .cx, w) orelse w / 2;
            const cy = p.len(i, .cy, h) orelse h / 2;
            to = to.of(.{ .a = r, .d = r, .e = cx, .f = cy });
            g.focus = .{ ((p.len(i, .fx, w) orelse cx) - cx) / r, ((p.len(i, .fy, h) orelse cy) - cy) / r };
            g.hole = std.math.clamp((p.len(i, .fr, w) orelse 0) / r, 0, 0.999);
            // One outside the rim is taken to it.
            const far = @sqrt(g.focus[0] * g.focus[0] + g.focus[1] * g.focus[1]);
            if (far > 0.999) for (&g.focus) |*v| {
                v.* *= 0.999 / far;
            };
            if (far < 1e-5) g.focus = .{ 0, 0 };
        } else {
            const x = p.len(i, .x1, w) orelse 0;
            const y = p.len(i, .y1, h) orelse 0;
            const dx = (p.len(i, .x2, w) orelse w) - x;
            const dy = (p.len(i, .y2, h) orelse 0) - y;
            if (dx == 0 and dy == 0) return .{ .plain = .{ .color = fromPx(pxOf(last, opacity)) } };
            to = to.of(.{ .a = dx, .b = dy, .c = -dy, .d = dx, .e = x, .f = y });
        }
        const back = to.back() orelse return .{ .plain = .{ .color = fromPx(pxOf(last, opacity)) } };
        g.to = .{ narrow(back.a), narrow(back.b), narrow(back.c), narrow(back.d), narrow(back.e), narrow(back.f) };
        try p.work.spend(4096);
        const steps = try p.gpa.alloc(u32, 1024);
        var k: usize = 0;
        for (steps, 0..) |*v, n| {
            const t = @as(f32, @floatFromInt(n)) / @as(f32, @floatFromInt(steps.len - 1));
            while (k < stops.items.len and stops.items[k][0] <= t) k += 1;
            if (k == 0) {
                v.* = fromPx(pxOf(stops.items[0][1], opacity));
            } else if (k == stops.items.len) {
                v.* = fromPx(pxOf(last, opacity));
            } else {
                const a = stops.items[k - 1];
                const b = stops.items[k];
                v.* = fromPx(pxOf(between(a[1], b[1], (t - a[0]) / (b[0] - a[0])), opacity));
            }
        }
        g.steps = steps;
        return .{ .gradient = g };
    }

    fn len(p: *const Painter, i: u32, key: svg.Key, of: f32) ?f32 {
        return svg.lengthOf(p.said(i, key) orelse return null, of);
    }

    // ── pictures inside ──────────────────────────────────────────────────────────────────────────

    const Picture = struct {
        to: [6]f32,
        pic: *const draw.png.Picture,
        opacity: f32,
        /// How many of its pixels lie in one here, each way.
        n: u32,

        fn eight(g: *const Picture, px: f32, py: f32) @Vector(8, u32) {
            var out: [8]u32 = undefined;
            for (&out, 0..) |*o, i| o.* = fromPx(g.at(px + @as(f32, @floatFromInt(i)), py));
            return out;
        }

        fn at(g: *const Picture, px: f32, py: f32) Px {
            const k = 1 / @as(f32, @floatFromInt(g.n));
            var sum: Px = @splat(0);
            for (0..g.n) |j| for (0..g.n) |i| {
                const x = px + (@as(f32, @floatFromInt(i)) + 0.5) * k - 0.5;
                const y = py + (@as(f32, @floatFromInt(j)) + 0.5) * k - 0.5;
                const u = g.to[0] * x + g.to[2] * y + g.to[4] - 0.5;
                const v = g.to[1] * x + g.to[3] * y + g.to[5] - 0.5;
                const fx = @floor(u);
                const fy = @floor(v);
                const a = u - fx;
                const b = v - fy;
                sum += g.one(fx, fy) * @as(Px, @splat((1 - a) * (1 - b))) + g.one(fx + 1, fy) * @as(Px, @splat(a * (1 - b))) +
                    g.one(fx, fy + 1) * @as(Px, @splat((1 - a) * b)) + g.one(fx + 1, fy + 1) * @as(Px, @splat(a * b));
            };
            return sum * @as(Px, @splat(k * k * g.opacity));
        }

        fn one(g: *const Picture, x: f32, y: f32) Px {
            const u: usize = @intFromFloat(std.math.clamp(x, 0, @as(f32, @floatFromInt(g.pic.width - 1))));
            const v: usize = @intFromFloat(std.math.clamp(y, 0, @as(f32, @floatFromInt(g.pic.height - 1))));
            const c = g.pic.rgba[(v * g.pic.width + u) * 4 ..][0..4];
            const a = @as(f32, @floatFromInt(c[3])) / 255;
            return .{ @as(f32, @floatFromInt(c[0])) * a / 255, @as(f32, @floatFromInt(c[1])) * a / 255, @as(f32, @floatFromInt(c[2])) * a / 255, a };
        }
    };

    fn picture(p: *Painter, i: u32, s: State, opacity: f32) Error!void {
        const d = p.d;
        if (p.looks != null) return;
        const data = std.mem.cutPrefix(u8, std.mem.trim(u8, d.get(i, .href) orelse return, " \t\r\n"), "data:image/png;base64,") orelse return;
        const base = std.base64.standard.decoderWithIgnore(" \t\r\n");
        const bytes = try p.gpa.alloc(u8, base.calcSizeUpperBound(data.len));
        defer p.gpa.free(bytes);
        const n = base.decode(bytes, data) catch return;
        var pic = draw.png.decodeUpTo(p.gpa, bytes[0..n], 2048) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else {};
        defer pic.deinit(p.gpa);
        try p.work.spend(4 * @as(u64, data.len) + @as(u64, pic.width) * pic.height);
        const w: f32 = @floatFromInt(pic.width);
        const h: f32 = @floatFromInt(pic.height);
        const into = viewport(d.get(i, .preserveAspectRatio), .{ 0, 0, w, h }, .{
            d.length(i, .x, d.view[2]) orelse 0,     d.length(i, .y, d.view[3]) orelse 0,
            d.length(i, .width, d.view[2]) orelse w, d.length(i, .height, d.view[3]) orelse h,
        });
        const m = s.m.of(into);
        const back = m.back() orelse return;
        p.outline.clear(1);
        p.outline.rect(0, 0, w, h, .{ 0, 0 });
        try p.outline.done();
        p.cover.clear(m);
        p.cover.fill(&p.outline);
        const to: [6]f32 = .{ narrow(back.a), narrow(back.b), narrow(back.c), narrow(back.d), narrow(back.e), narrow(back.f) };
        const dense: u32 = @intFromFloat(std.math.clamp(@ceil(back.most()), 1, 16));
        try p.work.spend(@as(u64, p.w) * p.h * dense * dense / 4);
        var brush: Brush = .{ .p = p, .s = &s, .how = if (s.only_shape) .{ .plain = .{ .color = 0xffffffff } } else .{ .picture = .{ .to = to, .pic = &pic, .opacity = opacity, .n = dense } } };
        try p.runs(.any, &brush);
    }

    // ── what cuts and what makes soft ────────────────────────────────────────────────────────────

    /// How much of each pixel is inside the clip `c` of the thing `i`, and inside `outer`.
    fn clipFrom(p: *Painter, c: u32, i: u32, m: Matrix, outer: ?[]const u8, deep: u8) Error![]u8 {
        var at = m;
        if (p.d.get(c, .clipPathUnits)) |u| if (std.mem.eql(u8, u, "objectBoundingBox")) {
            at = m.of(boxMatrix(try p.boxOf(i, .{}, 0)) orelse Matrix{ .a = 0, .d = 0 });
        };
        if (p.d.get(c, .transform)) |t| at = at.of(svg.matrixOf(t));
        const sheet = try p.layer();
        defer p.gpa.free(sheet);
        if (deep < most_deep) try p.inside(c, .{ .m = at, .style = try p.styleAt(c), .into = sheet, .only_shape = true, .deep = deep + 1 });
        var also: ?[]u8 = null;
        defer if (also) |a| p.gpa.free(a);
        if (deep < most_deep) if (p.pointed(c, .@"clip-path", .clipPath)) |k| if (k != c) {
            also = try p.clipFrom(k, i, m, null, deep + 8);
        };
        const out = try p.gpa.alloc(u8, sheet.len);
        for (out, sheet, 0..) |*o, v, n| {
            o.* = @intCast(v >> 24);
            if (also) |a| o.* = draw.color.mul255(o.*, a[n]);
            if (outer) |a| o.* = draw.color.mul255(o.*, a[n]);
        }
        return out;
    }

    /// Where the thing `i` is, without its strokes, in the units `in` leads to.
    fn boxOf(p: *Painter, i: u32, in: Matrix, deep: u8) Error!Box {
        var b: Box = .{};
        const d = p.d;
        if (deep >= most_deep) return b;
        try p.visit(i);
        switch (d.nodes[i].tag) {
            .g, .a, .svg, .@"switch", .symbol => {
                var c = i + 1;
                while (c < d.nodes[i].end) : (c = d.nodes[c].end) {
                    const m = if (d.get(c, .transform)) |t| in.of(svg.matrixOf(t)) else in;
                    join(&b, try p.boxOf(c, m, deep + 1));
                }
            },
            .use => if (d.target(d.get(i, .href) orelse return b)) |t| if (!(t <= i and i < d.nodes[t].end)) {
                var m = in.of(.{ .e = d.length(i, .x, d.view[2]) orelse 0, .f = d.length(i, .y, d.view[3]) orelse 0 });
                if (d.get(t, .transform)) |tr| m = m.of(svg.matrixOf(tr));
                join(&b, try p.boxOf(t, m, deep + 1));
            },
            .image => {
                const x = d.length(i, .x, d.view[2]) orelse 0;
                const y = d.length(i, .y, d.view[3]) orelse 0;
                for ([_]f32{ 0, 1 }) |u| for ([_]f32{ 0, 1 }) |v| b.add(in.at(.{ x + u * (d.length(i, .width, d.view[2]) orelse 0), y + v * (d.length(i, .height, d.view[3]) orelse 0) }));
            },
            else => if (try p.trace(i, p.root.of(in))) for (p.outline.points.items) |q| b.add(in.at(q)),
        }
        return b;
    }

    /// The pixels a mask or a filter works on.
    const Region = struct {
        x0: u32,
        y0: u32,
        x1: u32,
        y1: u32,

        fn holds(r: Region, n: usize, w: u32) bool {
            const x = n % w;
            const y = n / w;
            return x >= r.x0 and x < r.x1 and y >= r.y0 and y < r.y1;
        }
    };

    fn region(p: *Painter, what: u32, units: svg.Key, i: u32, m: Matrix) Error!Region {
        const d = p.d;
        var at = m;
        const own = if (d.get(what, units)) |u| std.mem.eql(u8, u, "userSpaceOnUse") else false;
        if (!own) at = m.of(boxMatrix(try p.boxOf(i, .{}, 0)) orelse return .{ .x0 = 0, .y0 = 0, .x1 = p.w, .y1 = p.h });
        const w: f32 = if (own) d.view[2] else 1;
        const h: f32 = if (own) d.view[3] else 1;
        const x = d.length(what, .x, w) orelse -0.1 * w;
        const y = d.length(what, .y, h) orelse -0.1 * h;
        const x1 = x + (d.length(what, .width, w) orelse 1.2 * w);
        const y1 = y + (d.length(what, .height, h) orelse 1.2 * h);
        var b: Box = .{};
        for ([_]Point{ .{ x, y }, .{ x1, y }, .{ x1, y1 }, .{ x, y1 } }) |q| b.add(at.at(q));
        return .{ .x0 = edge(b.x0, p.w), .y0 = edge(b.y0, p.h), .x1 = edge(b.x1, p.w), .y1 = edge(b.y1, p.h) };
    }

    fn edge(v: f32, most: u32) u32 {
        return @intFromFloat(std.math.clamp(@round(v), 0, @as(f32, @floatFromInt(most))));
    }

    /// Does to `sheet` what the filter `f` says.
    fn filtered(p: *Painter, f: u32, i: u32, m: Matrix, sheet: []u32) (Error || error{Unknown})!void {
        const d = p.d;
        try p.work.spend(d.nodes[f].end - f);
        // Everything must be known first: half a filter is worse than none.
        var c = f + 1;
        var count: usize = 0;
        while (c < d.nodes[f].end) : (c = d.nodes[c].end) switch (d.nodes[c].tag) {
            .feGaussianBlur, .feColorMatrix, .feFlood, .feOffset, .feComposite, .feBlend, .feMerge => {
                count += 1;
                if (count > 32) return error.Unknown;
            },
            else => return error.Unknown,
        };
        if (count == 0) return @memset(sheet, 0);
        const area = try p.region(f, .filterUnits, i, m);
        var arena: std.heap.ArenaAllocator = .init(p.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        // All of it happens in the filter's own area: what is outside is nothing, before it and after.
        const w = area.x1 - @min(area.x0, area.x1);
        const h = area.y1 - @min(area.y0, area.y1);
        const size = @as(usize, w) * h;
        if (size == 0) return @memset(sheet, 0);
        const source = try a.alloc(Px, size);
        for (0..h) |y| for (source[y * w ..][0..w], sheet[(area.y0 + y) * p.w + area.x0 ..][0..w]) |*o, v| {
            o.* = toPx(v);
        };
        var alpha: ?[]Px = null;
        var results: [32]struct { []const u8, []Px } = undefined;
        var n: usize = 0;
        c = f + 1;
        while (c < d.nodes[f].end) : (c = d.nodes[c].end) {
            try p.visit(c);
            const last = if (n > 0) results[n - 1][1] else source;
            const in = try p.input(a, d.get(c, .in), source, &alpha, results[0..n], last);
            const plain = if (d.get(c, .@"color-interpolation-filters") orelse d.get(f, .@"color-interpolation-filters")) |v| std.mem.eql(u8, v, "sRGB") else false;
            try p.work.spend(@as(u64, if (plain or d.nodes[c].tag == .feOffset or d.nodes[c].tag == .feFlood) 16 else 64) * size);
            const out = try a.alloc(Px, size);
            switch (d.nodes[c].tag) {
                .feFlood => {
                    var color: Color = .black;
                    if (d.get(c, .@"flood-color")) |v| color = svg.colorOf(v) orelse .black;
                    if (d.get(c, .@"flood-opacity")) |v| color.a *= svg.part(v) orelse 1;
                    @memset(out, pxOf(color, 1));
                },
                .feOffset => {
                    const o = m.at(.{ d.length(c, .dx, 1) orelse 0, d.length(c, .dy, 1) orelse 0 });
                    const zero = m.at(.{ 0, 0 });
                    const dx: i64 = @intFromFloat(@round(o[0] - zero[0]));
                    const dy: i64 = @intFromFloat(@round(o[1] - zero[1]));
                    for (out, 0..) |*v, at| {
                        const x = @as(i64, @intCast(at % w)) - dx;
                        const y = @as(i64, @intCast(at / w)) - dy;
                        v.* = if (x >= 0 and y >= 0 and x < w and y < h) in[@intCast(y * w + x)] else @splat(0);
                    }
                },
                .feGaussianBlur => {
                    var v: [2]f32 = .{ 0, 0 };
                    const many = svg.numbers(d.get(c, .stdDeviation) orelse "0", &v);
                    if (many == 1) v[1] = v[0];
                    @memcpy(out, in);
                    if (!plain) for (out) |*o| {
                        o.* = curve(o.*, draw.color.linear);
                    };
                    const sx = @max(v[0], 0) * narrow(@sqrt(m.a * m.a + m.b * m.b));
                    const sy = @max(v[1], 0) * narrow(@sqrt(m.c * m.c + m.d * m.d));
                    const line = try a.alloc(Px, @max(w, h));
                    if (sx > 0) for (0..h) |y| blur(out, y * w, 1, w, sx, line);
                    if (sy > 0) for (0..w) |x| blur(out, x, w, h, sy, line);
                    if (!plain) for (out) |*o| {
                        o.* = curve(o.*, encoded);
                    };
                },
                .feColorMatrix => {
                    const k = colorMatrix(d.get(c, .type) orelse "matrix", d.get(c, .values)) orelse return error.Unknown;
                    for (out, in) |*o, px| {
                        const v = if (plain) px else curve(px, draw.color.linear);
                        const s: Px = if (v[3] > 0) .{ v[0] / v[3], v[1] / v[3], v[2] / v[3], v[3] } else @splat(0);
                        var r: Px = undefined;
                        inline for (0..4) |row| r[row] = std.math.clamp(k[row][0] * s[0] + k[row][1] * s[1] + k[row][2] * s[2] + k[row][3] * s[3] + k[row][4], 0, 1);
                        const q: Px = .{ r[0] * r[3], r[1] * r[3], r[2] * r[3], r[3] };
                        o.* = if (plain) q else curve(q, encoded);
                    }
                },
                .feComposite, .feBlend => |tag| {
                    const under = try p.input(a, d.get(c, .in2), source, &alpha, results[0..n], last);
                    const mode: Mode = if (tag == .feBlend) std.meta.stringToEnum(Mode, d.get(c, .mode) orelse "normal") orelse return error.Unknown else .normal;
                    const op: Operator = if (tag == .feComposite) std.meta.stringToEnum(Operator, d.get(c, .operator) orelse "over") orelse return error.Unknown else .over;
                    var k: [4]f32 = undefined;
                    for (&k, [_]svg.Key{ .k1, .k2, .k3, .k4 }) |*v, key| v.* = d.length(c, key, 1) orelse 0;
                    for (out, in, under) |*o, x, y| {
                        const s = if (plain) x else curve(x, draw.color.linear);
                        const t = if (plain) y else curve(y, draw.color.linear);
                        const one: Px = @splat(1);
                        const sa: Px = @splat(s[3]);
                        const ta: Px = @splat(t[3]);
                        const r = if (tag == .feBlend) mode.blend(s, t) else switch (op) {
                            .over => over(s, t),
                            .in => s * ta,
                            .out => s * (one - ta),
                            .atop => s * ta + t * (one - sa),
                            .xor => s * (one - ta) + t * (one - sa),
                            .arithmetic => r: {
                                var v = @as(Px, @splat(k[0])) * s * t + @as(Px, @splat(k[1])) * s + @as(Px, @splat(k[2])) * t + @as(Px, @splat(k[3]));
                                v = @min(@max(v, @as(Px, @splat(0))), one);
                                break :r @min(v, @as(Px, @splat(v[3])));
                            },
                        };
                        o.* = if (plain) r else curve(r, encoded);
                    }
                },
                .feMerge => {
                    @memset(out, @splat(0));
                    var k = c + 1;
                    while (k < d.nodes[c].end) : (k = d.nodes[k].end) if (d.nodes[k].tag == .feMergeNode) {
                        try p.visit(k);
                        try p.work.spend(2 * size);
                        for (out, try p.input(a, d.get(k, .in), source, &alpha, results[0..n], last)) |*o, v| o.* = over(v, o.*);
                    };
                },
                else => unreachable,
            }
            results[n] = .{ d.get(c, .result) orelse "", out };
            n += 1;
        }
        @memset(sheet, 0);
        for (0..h) |y| for (sheet[(area.y0 + y) * p.w + area.x0 ..][0..w], results[n - 1][1][y * w ..][0..w]) |*o, v| {
            o.* = fromPx(v);
        };
    }

    /// What a step of a filter begins with. `alpha` is the shape alone, made when it is first asked for.
    fn input(p: *Painter, a: std.mem.Allocator, name: ?[]const u8, source: []Px, alpha: *?[]Px, results: anytype, last: []Px) Error![]Px {
        const want = name orelse return last;
        if (std.mem.eql(u8, want, "SourceGraphic")) return source;
        if (std.mem.eql(u8, want, "SourceAlpha")) {
            if (alpha.*) |made| return made;
            try p.work.spend(4 * source.len);
            const out = try a.alloc(Px, source.len);
            for (out, source) |*o, v| o.* = .{ 0, 0, 0, v[3] };
            alpha.* = out;
            return out;
        }
        var k = results.len;
        while (k > 0) {
            k -= 1;
            if (std.mem.eql(u8, results[k][0], want)) return results[k][1];
        }
        return last;
    }
};

const Operator = enum { over, in, out, atop, xor, arithmetic };

/// A 20 number table for what `feColorMatrix` says.
fn colorMatrix(kind: []const u8, values: ?[]const u8) ?[4][5]f32 {
    var v: [20]f32 = undefined;
    const n = svg.numbers(values orelse "", &v);
    if (std.mem.eql(u8, kind, "matrix")) {
        if (values == null) return .{ .{ 1, 0, 0, 0, 0 }, .{ 0, 1, 0, 0, 0 }, .{ 0, 0, 1, 0, 0 }, .{ 0, 0, 0, 1, 0 } };
        if (n != 20) return null;
        return .{ v[0..5].*, v[5..10].*, v[10..15].*, v[15..20].* };
    }
    if (std.mem.eql(u8, kind, "luminanceToAlpha")) return .{ @splat(0), @splat(0), @splat(0), .{ 0.2125, 0.7154, 0.0721, 0, 0 } };
    const turn = std.mem.eql(u8, kind, "hueRotate");
    if (!turn and !std.mem.eql(u8, kind, "saturate")) return null;
    const c: f32, const s: f32 = if (turn) blk: {
        const t = std.math.degreesToRadians(if (n > 0) v[0] else 0);
        break :blk .{ @cos(t), @sin(t) };
    } else .{ if (n > 0) v[0] else 1, 0 };
    const l: [3]f32 = .{ 0.213, 0.715, 0.072 };
    const around: [3][3]f32 = .{ .{ -0.213, -0.715, 0.928 }, .{ 0.143, 0.140, -0.283 }, .{ -0.787, 0.715, 0.072 } };
    var out: [4][5]f32 = @splat(@splat(0));
    for (0..3) |row| for (0..3) |col| {
        const own: f32 = if (row == col) 1 else 0;
        out[row][col] = l[col] + (own - l[col]) * c + around[row][col] * s;
    };
    out[3][3] = 1;
    return out;
}

/// How what is painted and what is there become one.
const Mode = enum {
    normal,
    multiply,
    screen,
    overlay,
    darken,
    lighten,
    @"color-dodge",
    @"color-burn",
    @"hard-light",
    @"soft-light",
    difference,
    exclusion,

    fn blend(m: Mode, s: Px, d: Px) Px {
        if (m == .normal or d[3] == 0) return over(s, d);
        if (s[3] == 0) return d;
        var out = over(s, d);
        inline for (0..3) |i| {
            const a = s[i] / s[3];
            const b = d[i] / d[3];
            out[i] = (1 - d[3]) * s[i] + (1 - s[3]) * d[i] + s[3] * d[3] * std.math.clamp(m.one(a, b), 0, 1);
        }
        return out;
    }

    fn one(m: Mode, a: f32, b: f32) f32 {
        return switch (m) {
            .normal => a,
            .multiply => a * b,
            .screen => a + b - a * b,
            .overlay => Mode.@"hard-light".one(b, a),
            .darken => @min(a, b),
            .lighten => @max(a, b),
            .@"color-dodge" => if (b == 0) 0 else if (a >= 1) 1 else b / (1 - a),
            .@"color-burn" => if (b >= 1) 1 else if (a <= 0) 0 else 1 - @min(1, (1 - b) / a),
            .@"hard-light" => if (a <= 0.5) 2 * a * b else 1 - 2 * (1 - a) * (1 - b),
            .@"soft-light" => if (a <= 0.5) b - (1 - 2 * a) * b * (1 - b) else b + (2 * a - 1) * ((if (b <= 0.25) ((16 * b - 12) * b + 4) * b else @sqrt(b)) - b),
            .difference => @abs(a - b),
            .exclusion => a + b - 2 * a * b,
        };
    }
};

/// Makes one line of `px` soft: `n` pixels, `step` apart, from `from` on. Three means, one after the other, are as good as the real
/// curve, and as quick however soft it gets.
fn blur(px: []Px, from: usize, step: usize, n: u32, sigma: f32, line: []Px) void {
    if (sigma < 2) {
        // The real curve, for what is so small that the steps of the means would show.
        var k: [8]f32 = undefined;
        const r: usize = @min(@as(usize, @intFromFloat(@ceil(3 * sigma))), k.len - 1);
        var sum: f32 = 0;
        for (k[0 .. r + 1], 0..) |*v, i| {
            const x = @as(f32, @floatFromInt(i)) / sigma;
            v.* = @exp(-x * x / 2);
            sum += if (i == 0) v.* else 2 * v.*;
        }
        for (line[0..n], 0..) |*o, i| {
            var v = pick(px, from, step, n, i) * @as(Px, @splat(k[0] / sum));
            for (1..r + 1) |j| v += (pick(px, from, step, n, @as(i64, @intCast(i)) - @as(i64, @intCast(j))) + pick(px, from, step, n, i + j)) * @as(Px, @splat(k[j] / sum));
            o.* = v;
        }
        for (line[0..n], 0..) |v, i| px[from + i * step] = v;
        return;
    }
    const d: i64 = @intFromFloat(@floor(@min(sigma, 4096) * 3 * @sqrt(2 * std.math.pi) / 4 + 0.5));
    // For an even width two lean to one side and the third is one wider, as SVG says.
    const spans: [3][2]i64 = if (@mod(d, 2) == 1) .{ .{ @divFloor(d, 2), @divFloor(d, 2) }, .{ @divFloor(d, 2), @divFloor(d, 2) }, .{ @divFloor(d, 2), @divFloor(d, 2) } } else .{ .{ @divFloor(d, 2), @divFloor(d, 2) - 1 }, .{ @divFloor(d, 2) - 1, @divFloor(d, 2) }, .{ @divFloor(d, 2), @divFloor(d, 2) } };
    for (spans) |s| {
        const k: Px = @splat(1 / @as(f32, @floatFromInt(s[0] + s[1] + 1)));
        var sum: Px = @splat(0);
        var i: i64 = -s[0];
        while (i < @min(s[1], n)) : (i += 1) sum += pick(px, from, step, n, i);
        for (line[0..n], 0..) |*o, c| {
            const x: i64 = @intCast(c);
            sum += pick(px, from, step, n, x + s[1]);
            o.* = @max(sum * k, @as(Px, @splat(0)));
            sum -= pick(px, from, step, n, x - s[0]);
        }
        for (line[0..n], 0..) |v, c| px[from + c * step] = v;
    }
}

fn pick(px: []const Px, from: usize, step: usize, n: u32, i: anytype) Px {
    return if (i >= 0 and i < n) px[from + @as(usize, @intCast(i)) * step] else @splat(0);
}

/// From the unit square to `b`. Null when it has no width or no height.
fn boxMatrix(b: Box) ?Matrix {
    if (!(b.x1 > b.x0 and b.y1 > b.y0)) return null;
    return .{ .a = b.x1 - b.x0, .d = b.y1 - b.y0, .e = b.x0, .f = b.y0 };
}

fn join(b: *Box, other: Box) void {
    if (other.empty()) return;
    b.add(.{ other.x0, other.y0 });
    b.add(.{ other.x1, other.y1 });
}

fn pxOf(c: Color, opacity: f32) Px {
    const a = c.a * opacity;
    return .{ c.r * a, c.g * a, c.b * a, a };
}

/// SVG mixes the colours and their alpha apart.
fn between(a: Color, b: Color, t: f32) Color {
    return .{ .r = a.r + (b.r - a.r) * t, .g = a.g + (b.g - a.g) * t, .b = a.b + (b.b - a.b) * t, .a = a.a + (b.a - a.a) * t };
}

fn over(s: Px, d: Px) Px {
    return s + d * @as(Px, @splat(1 - s[3]));
}

fn curve(px: Px, comptime f: fn (f32) f32) Px {
    if (px[3] <= 0 or (px[0] == 0 and px[1] == 0 and px[2] == 0)) return px;
    const a = px[3];
    return .{ f(@min(px[0] / a, 1)) * a, f(@min(px[1] / a, 1)) * a, f(@min(px[2] / a, 1)) * a, a };
}

/// The way back from `draw.color.linear`.
fn encoded(v: f32) f32 {
    return if (v <= 0.0031308) v * 12.92 else 1.055 * std.math.pow(f32, v, 1.0 / 2.4) - 0.055;
}

fn narrow(v: f64) f32 {
    return if (@abs(v) < 1e18) @floatCast(v) else 0;
}

fn toPx(v: u32) Px {
    const four: [4]u8 = @bitCast(v);
    const f: Px = @as(Px, @floatFromInt(@as(@Vector(4, u8), four))) * @as(Px, @splat(1.0 / 255.0));
    return @shuffle(f32, f, undefined, [4]i32{ 2, 1, 0, 3 });
}

fn fromPx(v: Px) u32 {
    const c = @min(@max(@shuffle(f32, v, undefined, [4]i32{ 2, 1, 0, 3 }), @as(Px, @splat(0))), @as(Px, @splat(1)));
    const four: [4]u8 = @as(@Vector(4, u8), @intFromFloat(c * @as(Px, @splat(255)) + @as(Px, @splat(0.5))));
    return @bitCast(four);
}

const testing = std.testing;

/// A picture of `text`, `size` × `size`.
fn drawn(comptime size: u32, text: []const u8, options: Options) ![size * size]u32 {
    var d: Drawing = try .read(testing.allocator, text);
    defer d.deinit();
    var out: [size * size]u32 = undefined;
    try paint(testing.allocator, &d, &out, size, size, options);
    return out;
}

fn near(want: u32, got: u32, by: i32) !void {
    const a: [4]u8 = @bitCast(want);
    const b: [4]u8 = @bitCast(got);
    for (a, b) |x, y| if (@abs(@as(i32, x) - y) > by) {
        std.debug.print("want {x:0>8}, got {x:0>8}\n", .{ want, got });
        return error.TestUnexpectedResult;
    };
}

test "two shapes that meet leave next to no line between them" {
    const p = try drawn(8, "<svg viewBox='0 0 8 8'><path d='M0 0h3.3v8h-3.3z'/><path d='M3.3 0h4.7v8h-4.7z'/></svg>", .{ .sharp = false });
    // Painted one after the other it would be 0xca at the most.
    for (p) |v| try testing.expect(v >= 0xf0000000);
}

test "a rectangle round one way only is sharp" {
    const p = try drawn(8, "<svg viewBox='0 0 8 8'><rect width='8' height='8' rx='0' ry='3' fill='#123456'/></svg>", .{});
    for (p) |v| try testing.expectEqual(@as(u32, 0xff123456), v);
}

test "colours: from the file, from around it, from classes, and from the desktop" {
    const s =
        \\<svg viewBox="0 0 4 4"><style>.a{fill:#00f}.ColorScheme-Text{color:#111}</style>
        \\<g fill="red"><path d="M0 0h1v4h-1z"/><path class="a" d="M1 0h1v4h-1z"/></g>
        \\<path class="ColorScheme-Text" fill="currentColor" d="M2 0h1v4h-1z"/><path style="fill:currentColor" d="M3 0h1v4h-1z"/></svg>
    ;
    const plain = try drawn(4, s, .{ .color = .{ .r = 0, .g = 1, .b = 0, .a = 1 } });
    try testing.expectEqualSlices(u32, &.{ 0xffff0000, 0xff0000ff, 0xff111111, 0xff00ff00 }, plain[0..4]);
    const ours = try drawn(4, s, .{ .scheme = .{ .text = .white, .background = .black, .highlight = .black } });
    try testing.expectEqual(@as(u32, 0xffffffff), ours[2]);
    try testing.expectEqual(@as(u32, 0xffff0000), ours[0]);
    const ink = try drawn(4, "<svg viewBox='0 0 4 4'><path fill='red' fill-opacity='.5' d='M0 0h4v4h-4z'/></svg>", .{ .ink = .white });
    try near(0x80808080, ink[5], 1);
}

test "a group is seen through as one, and a thing inside it by itself" {
    const p = try drawn(4, "<svg viewBox='0 0 4 4'><g opacity='.5'><path d='M0 0h4v2h-4z'/><path fill='#fff' d='M0 0h2v2h-2z'/></g><path opacity='.5' d='M0 2h4v2h-4z'/></svg>", .{});
    try near(0x80808080, p[0], 1);
    try near(0x80000000, p[3], 1);
    try near(0x80000000, p[15], 1);
}

test "gradients: across, down, out from the middle, and over and over" {
    const head =
        \\<svg viewBox="0 0 16 16"><defs><linearGradient id="a"><stop stop-color="#000"/><stop offset="1" stop-color="#fff"/></linearGradient>
        \\<linearGradient id="b" xlink:href="#a" gradientUnits="userSpaceOnUse" x1="0" y1="0" x2="0" y2="16"/>
        \\<linearGradient id="d" xlink:href="#a" x2=".5" spreadMethod="reflect"/>
        \\<radialGradient id="c" xlink:href="#a"/></defs>
    ;
    const a = try drawn(16, head ++ "<path fill='url(#a)' d='M0 0h16v16h-16z'/></svg>", .{});
    try near(0xff080808, a[0], 2);
    try near(0xff080808, a[240], 2);
    try near(0xfff7f7f7, a[15], 2);
    const b = try drawn(16, head ++ "<path fill='url(#b)' d='M0 0h16v16h-16z'/></svg>", .{});
    try near(0xff080808, b[15], 2);
    try near(0xfff7f7f7, b[240], 2);
    const c = try drawn(16, head ++ "<path fill='url(#c)' d='M0 0h16v16h-16z'/></svg>", .{});
    try near(0xff161616, c[16 * 8 + 8], 4);
    try near(0xffffffff, c[0], 1);
    const d = try drawn(16, head ++ "<path fill='url(#d)' d='M0 0h16v16h-16z'/></svg>", .{});
    try near(d[0], d[15], 1);
    try near(0xffefefef, d[7], 2);
    // None there: what the file says to take then, or nothing.
    const e = try drawn(4, "<svg viewBox='0 0 4 4'><path fill='url(#x) red' d='M0 0h4v2h-4z'/><path fill='url(#x)' d='M0 2h4v2h-4z'/></svg>", .{});
    try testing.expectEqual(@as(u32, 0xffff0000), e[0]);
    try testing.expectEqual(@as(u32, 0), e[12]);
}

test "clips, masks, and what is used twice" {
    const p = try drawn(8,
        \\<svg viewBox="0 0 8 8"><defs><clipPath id="c"><path d="M0 0h4v8h-4z"/></clipPath><mask id="m" maskUnits="userSpaceOnUse" x="0" y="0" width="8" height="8"><path fill="#fff" d="M0 0h8v4h-8z"/></mask>
        \\<path id="q" d="M0 0h2v2h-2z"/><symbol id="s" viewBox="0 0 1 1"><path fill="red" d="M0 0h1v1h-1z"/></symbol></defs>
        \\<g clip-path="url(#c)"><path mask="url(#m)" fill="lime" d="M0 0h8v8h-8z"/></g><use href="#q" x="6" y="6"/><use href="#s" x="6" width="2" height="2"/></svg>
    , .{});
    try testing.expectEqual(@as(u32, 0xff00ff00), p[0]);
    try testing.expectEqual(@as(u32, 0), p[4]);
    try testing.expectEqual(@as(u32, 0), p[8 * 4]);
    try testing.expectEqual(@as(u32, 0xff000000), p[63]);
    try testing.expectEqual(@as(u32, 0xffff0000), p[7]);
}

test "a shadow: soft, moved, and under the thing" {
    const p = try drawn(16,
        \\<svg viewBox="0 0 16 16"><filter id="f" x="-1" y="-1" width="3" height="3" color-interpolation-filters="sRGB"><feGaussianBlur in="SourceAlpha" stdDeviation="1"/><feOffset dy="2" result="s"/><feMerge><feMergeNode in="s"/><feMergeNode in="SourceGraphic"/></feMerge></filter>
        \\<path filter="url(#f)" fill="#fff" d="M4 4h8v8h-8z"/></svg>
    , .{});
    try testing.expectEqual(@as(u32, 0xffffffff), p[16 * 8 + 8]);
    // One pixel below the thing it is darker than three below, and above there is nearly none.
    const a = p[16 * 12 + 8] >> 24;
    const b = p[16 * 14 + 8] >> 24;
    try testing.expect(a > 190 and b < a and b > 20);
    try testing.expect(p[16 * 2 + 8] >> 24 < 5);
}

test "blur keeps what there is, however wide" {
    for ([_]f32{ 0.8, 1.7, 2, 3, 7.3 }) |sigma| {
        var px: [200]Px = @splat(@splat(0));
        px[100] = @splat(1);
        var line: [200]Px = undefined;
        blur(&px, 0, 1, 200, sigma, &line);
        var sum: f32 = 0;
        var wide: f32 = 0;
        for (px, 0..) |v, i| {
            const x = @as(f32, @floatFromInt(i)) - 100;
            sum += v[3];
            wide += v[3] * x * x;
        }
        try testing.expectApproxEqAbs(1, sum, 0.001);
        try testing.expectApproxEqAbs(sigma, @sqrt(wide), 0.12 * sigma + 0.05);
    }
}

test "an edge between two pixels is moved to one, unless it must not be" {
    const s = "<svg viewBox='0 0 16 16'><path d='M2.4 2.4h11.2v11.2h-11.2z'/></svg>";
    const sharp = try drawn(16, s, .{});
    for (sharp) |v| try testing.expect(v == 0 or v == 0xff000000);
    try testing.expectEqual(@as(u32, 0xff000000), sharp[16 * 2 + 2]);
    const soft = try drawn(16, s, .{ .sharp = false });
    try near(0x99000000, soft[16 * 2 + 8], 8);
}

test "an icon that isn't square keeps its shape, in the middle" {
    const p = try drawn(8, "<svg viewBox='0 0 8 4'><path d='M0 0h8v4h-8z'/></svg>", .{});
    try testing.expectEqual(@as(u32, 0), p[8]);
    try testing.expectEqual(@as(u32, 0xff000000), p[16]);
    try testing.expectEqual(@as(u32, 0xff000000), p[47]);
    try testing.expectEqual(@as(u32, 0), p[48]);
}

test "a file made to be slow ends" {
    var b: std.Io.Writer.Allocating = .init(testing.allocator);
    defer b.deinit();
    const w = &b.writer;
    try w.writeAll("<svg viewBox='0 0 8 8'><path id='a0' d='M0 0h8v8h-8z'/>");
    for (1..24) |i| {
        try w.print("<g id='a{d}'>", .{i});
        for (0..10) |_| try w.print("<use href='#a{d}'/>", .{i - 1});
        try w.writeAll("</g>");
    }
    try w.writeAll("<use id='r' href='#r'/></svg>");
    var d: Drawing = try .read(testing.allocator, b.written());
    defer d.deinit();
    var out: [64]u32 = undefined;
    try testing.expectError(error.TooMuch, paint(testing.allocator, &d, &out, 8, 8, .{}));
}

/// `head`, then `each` so many times, then `tail`.
fn repeated(head: []const u8, each: []const u8, n: usize, tail: []const u8) ![]u8 {
    const s = try testing.allocator.alloc(u8, head.len + each.len * n + tail.len);
    @memcpy(s[0..head.len], head);
    for (0..n) |i| @memcpy(s[head.len + i * each.len ..][0..each.len], each);
    @memcpy(s[s.len - tail.len ..], tail);
    return s;
}

test "whatever is gone through again is paid for again: small work for one, and a thousand are refused" {
    const gpa = testing.allocator;
    const px = try gpa.alloc(u8, 300 * 300 * 4);
    defer gpa.free(px);
    @memset(px, 0);
    const png = try draw.png.encode(gpa, 300, 300, px);
    defer gpa.free(png);
    const b64 = try gpa.alloc(u8, std.base64.standard.Encoder.calcSize(png.len));
    defer gpa.free(b64);
    _ = std.base64.standard.Encoder.encode(b64, png);

    const use = "<use href='#p'/>";
    for ([_]struct { []const u8, []const u8, usize, []const u8, []const u8 }{
        // A long path that paints nothing, one of tall edges, a picture far outside, and a gradient of many colours.
        .{ "<svg viewBox='0 0 16 16'><defs><path id='p' fill='none' d='M0 0", "h1 ", 800, "'/></defs>", use },
        .{ "<svg viewBox='0 0 16 16'><defs><path id='p' d='", "M1 0V16M9 0V16", 300, "'/></defs>", use },
        .{ "<svg viewBox='0 0 16 16'><defs><image id='p' x='99' href='data:image/png;base64,", b64, 1, "'/></defs>", use },
        .{ "<svg viewBox='0 0 16 16'><linearGradient id='g'>", "<stop offset='.5' stop-color='red'/>", 300, "</linearGradient>", "<path fill='url(#g)' d='M0 0h1v1z'/>" },
        // The look of what a clip is in, and the words of a thing that isn't shown.
        .{ "<svg viewBox='0 0 16 16'><g fill='", " ", 3000, "'><clipPath id='c'/></g>", "<g clip-path='url(#c)'/>" },
        .{ "<svg viewBox='0 0 16 16'><defs><g id='p' display='none' transform='", " ", 3000, "'/></defs>", use },
    }, 0..) |case, which| {
        errdefer std.debug.print("case {d}\n", .{which});
        const head = try repeated(case[0], case[1], case[2], case[3]);
        defer gpa.free(head);
        var out: [16 * 16]u32 = undefined;
        for ([_]usize{ 1, 1000 }) |n| {
            const text = try repeated(head, case[4], n, "</svg>");
            defer gpa.free(text);
            var d: Drawing = try .read(gpa, text);
            defer d.deinit();
            var work: Work = .{ .left = 1 << 22 };
            try testing.expectEqual(if (n == 1) {} else error.TooMuch, within(gpa, &d, &out, 16, 16, .{}, &work));
        }
    }
}

test "a file made to take all memory is refused before it has much" {
    const gpa = testing.allocator;
    for ([_]struct { []const u8, []const u8, usize, []const u8 }{
        .{ "<svg viewBox='0 0 16 16'><path d='M0 0", "c9e5 0 0 9e5 1 1", 2_000, "'/></svg>" },
        .{ "<svg viewBox='0 0 16 16'><path stroke='red' stroke-width='900' stroke-linecap='round' d='M0 0", "z", 20_000, "'/></svg>" },
        .{ "<svg viewBox='0 0 16 16'><filter id='f'><feMerge>", "<feMergeNode in='SourceAlpha'/>", 20_000, "</feMerge></filter><path filter='url(#f)' d='M0 0h16v16z'/></svg>" },
    }) |case| {
        const text = try repeated(case[0], case[1], case[2], case[3]);
        defer gpa.free(text);
        var out: [16 * 16]u32 = undefined;
        var d: Drawing = try .read(gpa, text);
        defer d.deinit();
        try testing.expectError(error.TooMuch, paint(gpa, &d, &out, 16, 16, .{}));
    }
}

test "a colour after many that aren't there is found, however many they are" {
    const text = try repeated("<svg viewBox='0 0 1 1'><path d='M0 0h1v1h-1z' fill='", "url()", 200_000, "red'/></svg>");
    defer testing.allocator.free(text);
    try testing.expectEqual(@as(u32, 0xffff0000), (try drawn(1, text, .{}))[0]);
}

test "no memory at any moment is only an error" {
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn run(gpa: std.mem.Allocator) !void {
            var d: Drawing = try .read(gpa,
                \\<svg viewBox="0 0 8 8"><defs><clipPath id="c"><circle cx="4" cy="4" r="3"/></clipPath><filter id="f"><feGaussianBlur stdDeviation="1"/></filter><linearGradient id="g"><stop/><stop offset="1" stop-color="#fff"/></linearGradient></defs>
                \\<g clip-path="url(#c)" opacity=".5"><path filter="url(#f)" fill="url(#g)" stroke="red" stroke-dasharray="1 2" d="M1 1h6v6h-6z"/></g></svg>
            );
            defer d.deinit();
            var out: [64]u32 = undefined;
            try paint(gpa, &d, &out, 8, 8, .{});
        }
    }.run, .{});
}

test "a damaged file is painted or refused, and never more" {
    const whole =
        \\<svg xmlns='a' viewBox='0 0 64 64'><defs><linearGradient id='g' x2='1'><stop stop-color='#f00'/><stop offset='1' stop-color='blue' stop-opacity='.5'/></linearGradient>
        \\<filter id='f'><feGaussianBlur stdDeviation='2'/></filter><clipPath id='c'><circle cx='32' cy='32' r='20'/></clipPath><mask id='m'><rect width='64' height='40' fill='#fff'/></mask></defs>
        \\<g clip-path='url(#c)' transform='rotate(20 32 32)'><rect x='4' y='6' width='50' height='40' rx='6' fill='url(#g)' filter='url(#f)'/><use href='#p' mask='url(#m)' x='3'/></g>
        \\<path id='p' d='M5 5c9 3 20-4 30 8a9 9 0 1 0 12 12z' stroke='#0a0' stroke-width='3' stroke-dasharray='4 2' fill-rule='evenodd'/></svg>
    ;
    var prng: std.Random.DefaultPrng = .init(2027_01_01);
    const r = prng.random();
    var buf: [whole.len]u8 = undefined;
    var out: [24 * 24]u32 = undefined;
    var good: usize = 0;
    for (0..1500) |_| {
        @memcpy(&buf, whole);
        for (0..r.intRangeAtMost(usize, 1, 6)) |_| {
            const at = r.uintLessThan(usize, buf.len);
            switch (r.uintLessThan(u8, 4)) {
                0 => buf[at] = r.int(u8),
                1 => buf[at] = "0123456789-.e#'<>/ "[r.uintLessThan(usize, 19)],
                // A piece from elsewhere in the file.
                2 => {
                    const n = r.uintLessThan(usize, @min(30, buf.len - at));
                    const from = r.uintLessThan(usize, buf.len - n);
                    for (0..n) |i| buf[at + i] = whole[from + i];
                },
                else => @memset(buf[at..@min(at + 8, buf.len)], '9'),
            }
        }
        const data = buf[0..if (r.boolean()) buf.len else r.uintLessThan(usize, buf.len)];
        var d = svg.Drawing.read(testing.allocator, data) catch |e| {
            try testing.expect(e != error.OutOfMemory);
            continue;
        };
        defer d.deinit();
        paint(testing.allocator, &d, &out, 24, 24, .{}) catch |e| {
            try testing.expect(e != error.OutOfMemory);
            continue;
        };
        good += 1;
        // No colour is brighter than it covers.
        for (out) |v| for ([_]u5{ 0, 8, 16 }) |by| try testing.expect((v >> by) & 255 <= v >> 24);
    }
    try testing.expect(good > 300);
}
