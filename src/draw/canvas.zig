//! The CPU canvas: draws boxes, shadows, gradients, paths, strokes, images and coverage masks
//! into a `wl_shm`-style buffer of `u32` pixels.
//!
//! Merged from lull's `window/canvas.zig` (clip rect, paths, strokes, images, masks for cached glyphs)
//! and ryos's `draw.zig` (superellipse corners with a runtime exponent, circles, premultiplied ARGB),
//! with the frost gradient from ryos's `ui.zig`. New here: soft box shadows from a formula (no blur
//! pass), and both pixel formats in one canvas.
//!
//! **Coordinates.** Drawing calls take logical pixels (`Rect`) and the canvas's `scale` turns them
//! into device pixels. Box edges snap to whole device pixels and borders to whole device-pixel
//! widths (geom.zig). `clip` is in device pixels; nothing outside it is touched.
//!
//! **Pixels.** One `u32` per pixel, `0xAARRGGBB`, as Wayland's XRGB8888 and ARGB8888 lay them out
//! in little-endian memory. ARGB is premultiplied. Blending is premultiplied source-over in both
//! formats; on XRGB the alpha byte is always written as 0xff.
//!
//! Every pixel's value depends only on the drawing call and the pixel, never on the clip, so a
//! redraw clipped to a dirty rectangle gives exactly the pixels of a full redraw.

const meter = @import("metrics");
const std = @import("std");
const builtin = @import("builtin");
const color_mod = @import("color.zig");
const geom = @import("geom.zig");
const raster = @import("raster.zig");

const Color = color_mod.Color;
const Premul = color_mod.Premul;
const Rect = geom.Rect;
const DeviceRect = geom.DeviceRect;
const Scale = geom.Scale;

/// The pixel formats the canvas writes.
pub const Format = enum {
    /// Opaque: the alpha byte is ignored by the compositor and always written as 0xff.
    xrgb8888,
    /// Premultiplied alpha: see-through glass.
    argb8888,
};

/// The default corner exponent: a superellipse `|x|^5 + |y|^5 = r^5` in each corner. Any exponent
/// above 2 meets the straight sides with zero curvature ("G2"); 5 is the curve tape, ryos and their
/// Hyprland config use. The GPU painter gets each shape's own.
pub const g2_exponent: f32 = 5;
/// A plain circular arc ("G1").
pub const circle_exponent: f32 = 2;
/// Exponents are kept in this range: 1 is a straight chamfer, 20 is nearly square.
pub const exponent_range: [2]f32 = .{ 1, 20 };

/// A border drawn inside a box's edge.
pub const Border = struct {
    /// In logical pixels. Snapped to whole device pixels, at least one when above 0.
    width: f32 = 0,
    color: Color = .transparent,
    /// At the bottom, when it isn't `color` all the way: it runs from the one to the other.
    bottom: ?Color = null,
    /// A see-through border lets the box's own fill through, as in CSS. Otherwise it lies beside the fill, and
    /// what is behind the box shows through.
    over: bool = false,

    /// The width of one device pixel, at every scale.
    pub const hairline: f32 = 0.001;

    /// The edge of a box filled with `fill`, from 0 (none) by 0.2 (a card: there, and not noticed) to 1 (sharp: 3:1, by
    /// which anyone finds a control). A hairline lighter than a dark fill, or darker than a light one. Equal steps of
    /// `strength` look like equal steps on any fill.
    ///
    /// The fill is taken as opaque. Under a see-through one what is behind shows too, and changes what the edge has to
    /// stand out from: 3:1 can be 2.7:1 on a fill of 0.88. Where you know what is behind, give what is seen,
    /// `.on(fill.on(behind), 1)`; over a desktop nobody knows, use a solid fill for a control that must be found.
    pub fn on(fill: Color, strength: f32) Border {
        if (!(strength > 0)) return .{};
        return .{ .width = hairline, .color = Edges.of(fill).at(strength), .over = true };
    }

    /// `on` with the light from above: a dark box shines most along its top, a light one is darkest along its
    /// bottom. For what is raised: a card, a button, an app's icon.
    pub fn lit(fill: Color, strength: f32) Border {
        if (!(strength > 0)) return .{};
        const edges: Edges = .of(fill);
        const most = edges.at(strength);
        const least = edges.at(strength * 0.5);
        const lighter = most.r > 0.5;
        return .{ .width = hairline, .color = if (lighter) most else least, .bottom = if (lighter) least else most, .over = true };
    }

    /// The edges a fill can have.
    const Edges = struct {
        solid: Premul,
        light: f32,
        ink: Color,

        fn of(fill: Color) Edges {
            const solid = fill.withAlpha(1).premultiplied();
            const light = luminance(solid);
            // Up to here white reaches 3:1, and from 0.1 black does.
            return .{ .solid = solid, .light = light, .ink = if (light < 0.18) .white else .black };
        }

        /// White or black, as see-through as it takes for a contrast of 3 to the power of `strength`: the least of
        /// the 255 there are that does, in the bytes it is drawn with.
        fn at(e: Edges, strength: f32) Color {
            const wanted = std.math.pow(f32, 3, @min(strength, 1));
            var low: u8 = 0;
            var high: u8 = 255;
            while (high - low > 1) {
                const middle = low + (high - low) / 2;
                if (e.contrast(middle) >= wanted) high = middle else low = middle;
            }
            return e.ink.withAlpha(@as(f32, @floatFromInt(high)) / 255);
        }

        /// Of the fill with `a` / 255 of the ink over it, as `Inks.put` mixes them, against the fill.
        fn contrast(e: Edges, a: u8) f32 {
            const there = luminance(e.solid.scale(255 - a).plus(e.ink.withAlpha(@as(f32, @floatFromInt(a)) / 255).premultiplied()));
            return (@max(there, e.light) + 0.05) / (@min(there, e.light) + 0.05);
        }

        fn luminance(p: Premul) f32 {
            return 0.2126 * lights[p.r] + 0.7152 * lights[p.g] + 0.0722 * lights[p.b];
        }

        /// `color.linear` of every byte.
        const lights: [256]f32 = made: {
            @setEvalBranchQuota(200_000);
            var t: [256]f32 = undefined;
            for (&t, 0..) |*v, i| v.* = color_mod.linear(@as(f32, @floatFromInt(i)) / 255);
            break :made t;
        };
    };

    fn shows(b: Border) bool {
        return !b.color.isClear() or !(b.bottom orelse Color.transparent).isClear();
    }

    /// Its colours along a box from `y0` to `y1`, over `fill` or beside it.
    fn inks(b: Border, fill: Premul, y0: i32, y1: i32) Inks {
        const first: Inks = .{ .fill = if (b.over) fill else .zero, .top = b.color };
        const last = b.bottom orelse return first;
        const rows: f32 = @floatFromInt(@max(y1 - y0 - 1, 1));
        return .{ .fill = first.fill, .top = b.color, .bottom = last, .y0 = y0, .share = 1 / rows };
    }
};

const Inks = struct {
    fill: Premul,
    top: Color,
    bottom: ?Color = null,
    y0: i32 = 0,
    share: f32 = 0,

    fn at(s: *const Inks, y: usize) Premul {
        const last = s.bottom orelse return s.put(s.top);
        const far = @as(f32, @floatFromInt(@as(i32, @intCast(y)) - s.y0)) * s.share;
        // Mixed as they are blended, so that a clear end doesn't darken the way there.
        const t = std.math.clamp(far, 0, 1);
        const a = s.top.a + (last.a - s.top.a) * t;
        if (!(a > 0)) return s.put(.transparent);
        const k = last.a * t / a;
        return s.put(s.top.withAlpha(1).mix(last.withAlpha(1), k).withAlpha(a));
    }
    fn put(s: *const Inks, color: Color) Premul {
        const p = color.premultiplied();
        return s.fill.scale(255 - p.a).plus(p);
    }
};

/// How a box is filled and edged.
pub const BoxStyle = struct {
    /// Corner radius in logical pixels; capped at half the shorter side.
    radius: f32 = 0,
    /// The corners' superellipse exponent: 5 (G2) by default, 2 for circular arcs.
    exponent: f32 = g2_exponent,
    fill: Color = .transparent,
    border: Border = .{},

    /// How much its edge hides of what lies behind, in thirds: `Cast.solid`.
    pub fn solid(b: *const BoxStyle) u2 {
        const fill = std.math.clamp(b.fill.a, 0, 1);
        var a = fill;
        if (b.border.width > 0) {
            const line = if (b.border.bottom) |last| (b.border.color.a + last.a) / 2 else b.border.color.a;
            a = std.math.clamp(line, 0, 1);
            if (b.border.over) a += fill * (1 - a);
        }
        return @intFromFloat(@round(a * 3));
    }
};

/// How a path is painted: filled, stroked, or both (fill first).
pub const PathStyle = struct {
    fill: Color = .transparent,
    stroke: Color = .transparent,
    /// Stroke width in logical pixels.
    stroke_width: f32 = 0,
    /// Whether the stroke joins each contour's end to its start.
    closed: bool = false,
    /// How sharp its upright and level lines are, from 0 to 1. At 0 it is drawn where it is, soft where a line lies
    /// between two device pixels. Up to 0.5 the lines move onto the pixels, as thick as they are, and what lies
    /// between them moves along, so the shape stays whole. From there to 1 the thickness goes to a whole number of
    /// pixels too: as clear as can be, and a little lighter or bolder at 1.25× than at 1×. For symbols; keep 0 for what
    /// moves, which would jump from pixel to pixel.
    sharp: f32 = 0,

    /// How far beyond its rectangle it can reach, in device pixels.
    pub fn reach(p: PathStyle, scale: Scale) i32 {
        const line = geom.toInt(@ceil(scale.px(@max(p.stroke_width, 0)) / 2)) + 1;
        return if (p.sharp > 0) line + Grid.most_moved else line;
    }
};

/// A soft shadow, as CSS `box-shadow` describes one (outer shadows only).
pub const Shadow = struct {
    /// How far it is moved, in logical pixels.
    dx: f32 = 0,
    dy: f32 = 0,
    /// The blur radius in logical pixels, as CSS means it: twice the Gaussian's standard deviation.
    blur: f32 = 0,
    /// How much bigger than the box it is, before blurring.
    spread: f32 = 0,
    color: Color = .transparent,
};

/// Where a shadow lies, against the box it belongs to, in device pixels.
pub const Cast = struct {
    /// How far it is moved right and down.
    dx: f32,
    /// See `dx`.
    dy: f32,
    /// How much bigger than the box it is on each side.
    spread: f32,
    /// The Gaussian's standard deviation; 0 for a hard shadow. A little more than the blur asks for: a pixel shows
    /// what falls on all of it, and that blurs as well.
    sigma: f32,

    /// Its places are kept in 64ths of a pixel, which the painter on the card can say exactly too.
    pub const fine = 64;
    /// The farthest it is moved or spread.
    pub const far = 1 << 14;

    /// What `sh` is at `scale`.
    pub fn of(sh: Shadow, scale: Scale) Cast {
        const s = scale.factor();
        const blur = @max(sh.blur, 0) * s / 2;
        return .{
            .dx = kept(sh.dx * s),
            .dy = kept(sh.dy * s),
            .spread = kept(sh.spread * s),
            .sigma = if (blur > 0) @sqrt(@min(blur, far) * @min(blur, far) + 1.0 / 12.0) else 0,
        };
    }

    fn kept(v: f32) f32 {
        return @round(std.math.clamp(if (v == v) v else 0, -far, far) * fine) / fine;
    }

    /// Whether all of it lies under its box, so that none of it is seen.
    pub fn hidden(c: Cast) bool {
        return c.sigma == 0 and @max(@abs(c.dx), @abs(c.dy)) <= -c.spread;
    }

    /// How far from the box it reaches at most, moved or not.
    fn reach(c: Cast) f32 {
        return c.spread + 3 * c.sigma;
    }

    /// The shape that throws it.
    pub fn shape(c: Cast, box: Shape) Shape {
        const hw = @max(box.hw + c.spread, 0);
        const hh = @max(box.hh + c.spread, 0);
        // As CSS has it: a square corner stays square however far the shadow spreads, and a small radius grows less.
        const by = c.spread;
        const near = if (by > 0) @min(box.r / by, 1) - 1 else 0;
        const r = if (by > 0 and box.r <= 0) 0 else box.r + by * (1 + near * near * near);
        return .{ .cx = box.cx + c.dx, .cy = box.cy + c.dy, .hw = hw, .hh = hh, .r = std.math.clamp(r, 0, @min(hw, hh)), .e = box.e };
    }
};

/// One colour stop of a gradient: `at` runs from 0 (start) to 1 (end).
pub const Stop = struct { at: f32, color: Color };

/// The most stops a gradient has.
pub const max_stops = 4;

/// A linear gradient inside a box shape (the frost sheen of ryos's glass is one).
pub const Gradient = struct {
    rect: Rect,
    radius: f32 = 0,
    exponent: f32 = g2_exponent,
    /// CSS angle in degrees: 0 points up, 90 points right, 180 points down.
    angle: f32 = 180,
    stops: [max_stops]Stop = @splat(.{ .at = 0, .color = .transparent }),
    stop_count: u8 = 0,
};

/// A picture: premultiplied `0xAARRGGBB` pixels, top row first.
pub const Image = struct {
    pixels: []const u32,
    width: u32,
    height: u32,
    /// Pixels per row; 0 means `width`.
    stride: u32 = 0,
    /// Changes whenever the pixels change (a generation counter). The damage tracker compares it,
    /// not the pixels.
    id: u64 = 0,
    /// Draws it all in this colour: of its pixels only how much they cover counts. For a symbol painted once and shown in the
    /// colour of the words beside it, also while that changes.
    ink: ?Color = null,

    /// The device pixels it covers when it is drawn in `rect`. Where that is as big as the picture, each of its pixels is on one of the
    /// screen's, wherever `rect` begins. With both edges rounded by themselves, a box of 17 at 125 %, 21.25 pixels, is 21 wide in
    /// one place and 22 in another, and a picture of 21 was mixed anew there.
    pub fn place(img: *const Image, rect: Rect, scale: geom.Scale) DeviceRect {
        const dest = rect.snap(scale);
        const wide = @abs(scale.device(rect.w) - @as(f64, @floatFromInt(img.width)));
        const high = @abs(scale.device(rect.h) - @as(f64, @floatFromInt(img.height)));
        // A size of its own, rounded to logical pixels, may be half a pixel off.
        if (dest.isEmpty() or !(wide < 0.51 and high < 0.51)) return dest;
        return .{
            .x0 = dest.x0,
            .y0 = dest.y0,
            .x1 = dest.x0 +| std.math.lossyCast(i32, img.width),
            .y1 = dest.y0 +| std.math.lossyCast(i32, img.height),
        };
    }

    fn inkOf(img: *const Image) ?Premul {
        return if (img.ink) |c| c.premultiplied() else null;
    }
};

/// Scratch for one path: a coverage mask and the rasteriser's accumulator. Statics cost nothing
/// until touched, so `shared_scratch` (2 MB, enough for a 512 × 512 device-pixel path) can sit
/// in every program. One canvas per thread may use it; give other threads their own.
pub const Scratch = struct {
    /// How much of a path is rasterised at a time, in device pixels per side.
    pub const side = 512;
    /// The same for one whose edges are counted finely (`Raster.initFine`).
    const fine_side = 126;
    mask: [side * side]f32 = undefined,
    acc: [(side + 2) * side]f32 = undefined,

    comptime {
        std.debug.assert(raster.Raster.cellsFor(fine_side, fine_side, true) <= (side + 2) * side);
    }

    /// The same memory for a long stroke, which needs neither.
    fn segments(s: *Scratch) []StrokeSegment {
        return @ptrCast(s.acc[0 .. s.acc.len - s.acc.len % (@sizeOf(StrokeSegment) / 4)]);
    }
};

/// Optional storage for repeated corners and shadows. Initialise with `.{}`.
/// Masks depend only on geometry. They can be reused across frames and colours.
pub const PaintCache = struct {
    busy: std.atomic.Mutex = .unlocked,
    shadows: ShadowTiles = .{},
    corners: Corners = .{},
    /// How often in a row a shared repaint lacked something, such as with more shadows than are kept, and all was painted again.
    missed: u8 = 0,

    /// The corners that strips of a picture lacked (`Canvas.Split.corners`).
    pub const Wanted = struct {
        keys: [8]std.atomic.Value(u64) = @splat(.init(0)),

        fn add(w: *Wanted, key: Corners.Key) void {
            const v: u64 = @bitCast(key);
            for (&w.keys) |*slot| {
                const there = slot.cmpxchgStrong(0, v, .monotonic, .monotonic) orelse return;
                if (there == v) return;
            }
        }
    };

    /// Works out the corners strips asked for. With the lock held, and nobody asking any more.
    pub fn addCorners(cache: *PaintCache, wanted: *const Wanted) void {
        for (&wanted.keys) |*slot| {
            const v = slot.load(.monotonic);
            if (v != 0) _ = cache.corners.of(@bitCast(v));
        }
    }
};

/// The default scratch, for the UI thread.
pub var shared_scratch: Scratch = .{};

/// Shared by default. As with scratch, unused pages cost no resident memory.
pub var shared_cache: PaintCache = .{};

/// Gives back `shared_scratch`'s memory and the shadows of `shared_cache`, which are worked out again when they are drawn.
/// On the thread that draws.
pub fn giveBack() void {
    forget(std.mem.asBytes(&shared_scratch));
    const cache = &shared_cache;
    if (!cache.busy.tryLock()) return;
    defer cache.busy.unlock();
    cache.shadows.tiles = @splat(.{});
    forget(std.mem.asBytes(&cache.shadows.masks));
    forget(std.mem.asBytes(&cache.shadows.wide));
}

/// Hands the whole pages of `all` back to the kernel: what is in them is lost, and they cost memory again when written to.
pub fn forget(all: []u8) void {
    const page = std.heap.pageSize();
    const from = std.mem.alignForward(usize, @intFromPtr(all.ptr), page);
    const to = std.mem.alignBackward(usize, @intFromPtr(all.ptr) + all.len, page);
    if (to > from) _ = std.os.linux.madvise(@ptrFromInt(from), to - from, std.os.linux.MADV.DONTNEED);
}

/// How edges are mixed: letters, symbols and paths, and the round corners of boxes and pictures.
///
/// A screen's numbers aren't light: 128 gives off a fifth of what 255 does. An edge pixel half covered by white
/// on black that gets 128 is darker than half, so light words on a dark window come out thinner than the font's, and
/// dark words on a light one bolder: by 22 and 17 % (Inter, 12 to 15 px, against the light of a 16 times bigger
/// drawing). `Ink` looks at what is under each pixel and corrects as much of that as `Tone` asks for.
///
/// All of it is right by the light meter, but not what anyone is used to: fonts are made to be read as browsers and
/// editors draw them. So by default it is a little: light words 5 to 11 % bolder than in Chromium, dark ones 3 %
/// lighter.
pub const Tone = struct {
    /// Lighter ink than what is under it. 0 mixes the numbers, 1 the light.
    light: f32 = 0.3,
    /// Darker ink than what is under it. Up from 0 it gets thinner.
    dark: f32 = 0,

    /// Mixes the numbers, as most toolkits do.
    pub const plain: Tone = .{ .light = 0, .dark = 0 };
};

/// A colour ready to be drawn through coverage.
pub const Ink = struct {
    color: Premul,
    /// How far the coverage bends for each step between ink and ground, for each byte of a pixel: where the ink is
    /// the lighter of the two, and where it is the darker. `whole` is as far as a bend goes.
    up: [4]i16,
    down: [4]i16,

    /// What `inkStep`'s sums make 1 of: 16384 * 65536 / 255².
    const whole = 16513;

    /// What a dark and a light window mostly are. The bend is exact there, and near enough elsewhere.
    const dark_ground = 20;
    const light_ground = 242;

    /// `color` in the tone `tone`.
    pub fn init(color: Premul, tone: Tone) Ink {
        var ink: Ink = .{ .color = color, .up = undefined, .down = undefined };
        const own: [4]u8 = @bitCast(color.pixel());
        const keep = 255 - color.a;
        for (&ink.up, &ink.down, own, 0..) |*up, *down, c, i| {
            // The alpha isn't light.
            if (i == 3) {
                up.* = 0;
                down.* = 0;
                continue;
            }
            // Mixing light instead of numbers bends the coverage `a` by about a(1 - a)(ink - ground)/(ink + ground).
            // The ink over its ground is at least as far from 0 as from the ground, so no bend passes `whole`.
            const lit = @as(f32, @floatFromInt(c +| color_mod.mul255(dark_ground, keep)));
            up.* = @intFromFloat(@floor(color_mod.unit(tone.light) * whole / (lit + dark_ground)));
            const unlit = @as(f32, @floatFromInt(c +| color_mod.mul255(light_ground, keep)));
            down.* = @intFromFloat(@floor(color_mod.unit(tone.dark) * whole / @max(unlit + light_ground, 255)));
        }
        return ink;
    }

    /// Whether it bends only where it is the lighter of the two, as with `Tone`'s own numbers.
    fn lifts(ink: *const Ink) bool {
        return @reduce(.And, @as(@Vector(4, i16), ink.down) == @as(@Vector(4, i16), @splat(0)));
    }
};

/// A buffer to draw into.
pub const Canvas = struct {
    pixels: []u32,
    width: usize,
    height: usize,
    /// Pixels per row (at least `width`).
    stride: usize,
    format: Format,
    scale: Scale = .one,
    /// Drawing never touches pixels outside this. In device pixels.
    clip: DeviceRect,
    scratch: *Scratch = &shared_scratch,
    /// How edges are mixed.
    tone: Tone = .{},
    /// Set to null to draw without caching or supply a private cache.
    /// A busy cache never stalls a frame. Path scratch remains per thread.
    cache: ?*PaintCache = &shared_cache,
    /// Set by `draw.replay` on a canvas that paints one strip of a picture while other threads
    /// paint the rest. Leave it null.
    split: ?Split = null,

    /// How a canvas shares its caches with other strips of the same picture: nobody changes them
    /// meanwhile. Whoever splits holds the paint cache's lock, and paints it all again on its own
    /// when something was missing.
    pub const Split = struct {
        /// Set when something wasn't in a cache that belongs there.
        missed: *std.atomic.Value(bool),
        /// Corners the cache lacked. The strip did without: they save time, and that is all.
        corners: *PaintCache.Wanted,
        /// What `clip` would be if the picture weren't split.
        clip: DeviceRect,
    };

    fn tryCache(c: *const Canvas) ?*PaintCache {
        const cache = c.cache orelse return null;
        if (c.split != null) return cache;
        return if (cache.busy.tryLock()) cache else null;
    }

    /// Gives back what `tryCache` returned.
    fn doneWith(c: *const Canvas, cache: *PaintCache) void {
        if (c.split == null) cache.busy.unlock();
    }

    /// A canvas over `pixels` (`width * height`, tightly packed), clipped to the whole buffer.
    pub fn init(pixels: []u32, width: usize, height: usize, format: Format, scale: Scale) Canvas {
        std.debug.assert(pixels.len >= width * height);
        return .{
            .pixels = pixels,
            .width = width,
            .height = height,
            .stride = width,
            .format = format,
            .scale = scale,
            .clip = .whole(width, height),
        };
    }

    /// The whole buffer.
    pub fn whole(c: *const Canvas) DeviceRect {
        return .whole(c.width, c.height);
    }

    /// `r` cut to the clip and the buffer.
    pub fn bounds(c: *const Canvas, r: DeviceRect) DeviceRect {
        return r.meet(c.clip).meet(c.whole());
    }

    fn row(c: *Canvas, y: usize) []u32 {
        return c.pixels[y * c.stride ..][0..c.width];
    }

    /// Writes `background` over `r` (cut to the clip) without blending: the window's colour, and usually
    /// transparent on ARGB. This is how a dirty rectangle starts. On XRGB nothing can be behind the window, so a
    /// see-through colour is written solid: a glass theme looks like the plain one there.
    pub fn clear(c: *Canvas, r: DeviceRect, background: Color) void {
        const area = c.bounds(r);
        if (area.isEmpty()) return;
        const value = (if (c.format == .xrgb8888) background.withAlpha(1) else background).pixel();
        // Streaming a whole 4K buffer with explicit vector stores regressed on
        // Alder Lake. Keep the original memset for large clears (bench-canvas).
        const large = area.area() >= 4 * 1024 * 1024;
        for (@intCast(area.y0)..@intCast(area.y1)) |y| {
            const line = c.row(y)[@intCast(area.x0)..@intCast(area.x1)];
            if (large) @memset(line, value) else fillWords(line, value);
            if (comptime meter.enabled) if (y == area.y0) meter.firstRow();
        }
    }

    /// Blends one premultiplied colour over pixel (`x`, `y`). No clip check.
    pub fn blendAt(c: *Canvas, x: usize, y: usize, src: Premul) void {
        const at = y * c.stride + x;
        c.pixels[at] = if (src.a == 255) src.pixel() else over(c.format, c.pixels[at], src);
    }

    /// `color` on the part `cover` / 255 of a pixel: the edge of a box, a picture, a gradient.
    fn blendPart(c: *Canvas, x: usize, y: usize, color: Premul, cover: u8) void {
        if (cover == 255) return c.blendAt(x, y, color);
        if (cover > 0) inkRow(c.format, c.row(y)[x..][0..1], &.{cover}, &.init(color, c.tone));
    }

    /// `blendPart` on a stretch of a row.
    fn blendPartSpan(c: *Canvas, y: usize, x0: usize, x1: usize, color: Premul, cover: u8) void {
        if (cover == 255) return overSpan(c.format, c.row(y)[x0..x1], color);
        if (cover == 0) return;
        const ink: Ink = .init(color, c.tone);
        const part: [64]u8 = @splat(cover);
        var x = x0;
        while (x < x1) : (x += part.len) {
            const n = @min(part.len, x1 - x);
            inkRow(c.format, c.row(y)[x..][0..n], part[0..n], &ink);
        }
    }

    fn blendSpan(c: *Canvas, y: usize, x0: usize, x1: usize, src: Premul) void {
        if (x1 <= x0 or src.a == 0) return;
        const line = c.row(y)[x0..x1];
        if (src.a == 255) {
            fillWords(line, src.pixel());
            return;
        }
        overSpan(c.format, line, src);
    }

    /// Blends `color` over a device rectangle (cut to the clip).
    pub fn fillRect(c: *Canvas, r: DeviceRect, color: Color) void {
        const area = c.bounds(r);
        if (area.isEmpty()) return;
        const p = color.premultiplied();
        for (@intCast(area.y0)..@intCast(area.y1)) |y| c.blendSpan(y, @intCast(area.x0), @intCast(area.x1), p);
    }

    /// The device-space shape of a box: its snapped edges, radius and exponent.
    pub fn shapeOf(c: *const Canvas, rect: Rect, radius: f32, exponent: f32) Shape {
        const d = rect.snap(c.scale);
        return Shape.init(d, c.scale.px(radius), exponent);
    }

    /// `box` with its edges between pixels, where they are, and its shadow: for a box that moves
    /// (`Glide`), and for a dot (`circle`).
    pub fn boxBetween(c: *Canvas, rect: Rect, style: BoxStyle, sh: ?Shadow) void {
        if (rect.isEmpty()) return;
        const shape: Shape = .between(rect, c.scale, style.radius, style.exponent);
        if (sh) |shade| c.shadowAround(rect, shape, style.solid(), shade);
        const area = c.bounds(rect.cover(c.scale, 1));
        if (area.isEmpty()) return;
        const bw = @min(c.scale.line(style.border.width), @min(shape.hw, shape.hh));
        const fill = style.fill.premultiplied();
        const whole_box = rect.snap(c.scale);
        const inks = style.border.inks(fill, whole_box.y0, whole_box.y1);
        if (fill.a == 0 and !(bw > 0 and style.border.shows())) return;
        var paints: Paints = .{ .fill = .init(fill, c.tone), .edge = .init(if (bw > 0) inks.at(@intCast(area.y0)) else Premul.zero, c.tone) };
        const two = bw > 0 and inks.bottom != null;
        const sides = 0.5 + bw;
        const corners = @max(shape.r, sides);
        const between_sides = shape.columnsBetween(sides, area);
        const between_corners = shape.columnsBetween(corners, area);
        for (@intCast(area.y0)..@intCast(area.y1)) |y| {
            if (two) paints.edge = .init(inks.at(y), c.tone);
            const py = @as(f32, @floatFromInt(y)) + 0.5;
            var row_: Shape.Runs = .{ .from = area.x0, .to = area.x1, .whole = between_sides };
            var solid = false;
            if (@abs(py - shape.cy) - shape.hh > -corners) {
                row_ = shape.runs(py, bw, area);
                solid = row_.whole[0] < row_.whole[1];
                if (!solid) row_.whole = between_corners;
            }
            const from, const to = row_.whole;
            c.edgeStretch(y, row_.from, from, &shape, bw, &paints);
            if (solid)
                c.blendSpan(y, @intCast(from), @intCast(to), fill)
            else if (from < to) {
                // Past the corners, or the sides, a row is all alike.
                const at: Share = .of(shape.near(@as(f32, @floatFromInt(from)) + 0.5, py, bw), bw);
                if (at == Share.whole)
                    c.blendSpan(y, @intCast(from), @intCast(to), fill)
                else
                    c.blendPartSpan(y, @intCast(from), @intCast(to), at.color(fill, paints.edge.color), at.cover);
            }
            c.edgeStretch(y, to, row_.to, &shape, bw, &paints);
        }
    }

    /// Row `y` of a box from `x0` to `x1`, each pixel by where it is against the box's edge.
    fn edgeStretch(c: *Canvas, y: usize, x0: i32, x1: i32, shape: *const Shape, border: f32, paints: *const Paints) void {
        if (border == 0) return c.edgeInked(y, x0, x1, shape, &paints.fill);
        var parts: [64]Share = undefined;
        var x = x0;
        while (x < x1) {
            const n: usize = @intCast(@min(x1 - x, parts.len));
            shape.shares(x, @as(f32, @floatFromInt(y)) + 0.5, border, parts[0..n]);
            const line = c.row(y)[@intCast(x)..][0..n];
            var i: usize = 0;
            while (i < n) {
                const from = i;
                while (i < n and parts[i] == Share.whole) i += 1;
                if (i > from) {
                    c.blendSpan(y, @as(usize, @intCast(x)) + from, @as(usize, @intCast(x)) + i, paints.fill.color);
                    continue;
                }
                c.blendShare(&line[i], parts[i], paints);
                i += 1;
            }
            x += @intCast(n);
        }
    }

    /// `edgeStretch` for a box of one colour: many pixels at once.
    fn edgeInked(c: *Canvas, y: usize, x0: i32, x1: i32, shape: *const Shape, ink: *const Ink) void {
        const py = @as(f32, @floatFromInt(y)) + 0.5;
        var covers: [64]u8 = undefined;
        var x = x0;
        while (x < x1) {
            const n: usize = @intCast(@min(x1 - x, covers.len));
            var i: usize = 0;
            while (i < n) : (i += lanes) covers[i..][0..lanes].* = bytesOf(shape.nearRow(Shape.middles(x + @as(i32, @intCast(i))), py, 0).cover(0));
            inkRow(c.format, c.row(y)[@intCast(x)..][0..n], covers[0..n], ink);
            x += @intCast(n);
        }
    }

    /// One pixel of a box's edge.
    fn blendShare(c: *const Canvas, pixel: *u32, part: Share, paints: *const Paints) void {
        if (part.cover == 0) return;
        if (part.cover == 255) {
            pixel.* = over(c.format, pixel.*, part.color(paints.fill.color, paints.edge.color));
            return;
        }
        var mixed: Ink = undefined;
        inkRow(c.format, pixel[0..1], &.{part.cover}, paints.at(part, c.tone, &mixed));
    }

    /// A box: filled, with an optional border inside its edge. Corners are superellipses.
    pub fn box(c: *Canvas, rect: Rect, style: BoxStyle) void {
        const outer = rect.snap(c.scale);
        // Snapped square edges cover whole pixels. No distance calculation is needed.
        if (style.radius == 0 and style.border.width == 0) return c.fillRect(outer, style.fill);
        const area = c.bounds(outer);
        if (area.isEmpty()) return;
        const shape = Shape.init(outer, c.scale.px(style.radius), style.exponent);
        const bw = @min(c.scale.line(style.border.width), @min(shape.hw, shape.hh));
        const fill = style.fill.premultiplied();
        const inks = style.border.inks(fill, outer.y0, outer.y1);
        if (fill.a == 0 and !(bw > 0 and style.border.shows())) return;
        const key = Corners.keyOf(shape, outer, bw);
        const cache = if (key != null) c.tryCache() else null;
        defer if (cache) |owned| c.doneWith(owned);
        const corner = if (cache) |owned| owned.corners.get(key.?, c.split) else null;
        // A quarter at a time, mirrored; the paths below are for small clips of big boxes.
        if (c.boxQuarters(outer, area, shape, corner, bw, fill, &inks)) return;
        for (@intCast(area.y0)..@intCast(area.y1)) |y| {
            const edge = if (bw > 0) inks.at(y) else Premul.zero;
            const py = @as(f32, @floatFromInt(y)) + 0.5;
            const iy: i32 = @intCast(y);
            const cy = @min(iy - outer.y0, outer.y1 - 1 - iy);
            var x0: usize, const x_end = shape.coverSpan(py, @intCast(area.x0), @intCast(area.x1));
            const span0, const span1 = shape.solidSpan(py, bw, x0, x_end);
            // On the top and bottom edges, between the corners, every pixel is as far from the
            // edge as the next: one colour, worked out once and blended a span at a time (the
            // edge rows were a tenth of a full frame, one pixel at a time; zui 2026-12-11).
            const flat0, const flat1 = shape.flatSpan(py, x0, x_end);
            while (x0 < x_end) : (x0 += 1) {
                if (x0 == span0 and span1 > span0) {
                    c.blendSpan(y, span0, span1, fill);
                    x0 = span1 - 1;
                    continue;
                }
                const px = @as(f32, @floatFromInt(x0)) + 0.5;
                const ix: i32 = @intCast(x0);
                const cx = @min(ix - outer.x0, outer.x1 - 1 - ix);
                const at: Share = if (corner) |k| k.at(cx, cy) orelse .of(shape.near(px, py, bw), bw) else .of(shape.near(px, py, bw), bw);
                if (x0 == flat0 and flat1 > flat0) {
                    c.blendPartSpan(y, flat0, flat1, at.color(fill, edge), at.cover);
                    x0 = flat1 - 1;
                    continue;
                }
                c.blendPart(x0, y, at.color(fill, edge), at.cover);
            }
        }
    }

    /// `box` a quarter at a time. A snapped box is symmetric to the bit: pixel x and pixel
    /// `x0 + x1 - 1 - x` have the same `|px - cx|` (both sides are whole or half numbers, exact in
    /// f32), so the same `distance`, and so have rows y and `y0 + y1 - 1 - y`. Each row of the top
    /// half is walked once, from where its cover starts to where its solid or flat middle starts;
    /// each distance worked out there is drawn up to four times. No span searches: the walk itself
    /// finds the ends. Returns false (and draws nothing) when the clip is so small against the
    /// box that walking the box's own edges would cost more than the old way.
    ///
    /// A border of two colours has another on each row: the two rows' edges are then kept apart.
    fn boxQuarters(c: *Canvas, outer: DeviceRect, area: DeviceRect, s: Shape, corner: ?*const Corners.Corner, bw: f32, fill: Premul, inks: *const Inks) bool {
        // The mirror is exact while `px` and `|px - cx|` are: whole and half numbers well under 2^23.
        const limit = 1 << 22;
        if (@max(@abs(outer.x0), @abs(outer.x1), @abs(outer.y0), @abs(outer.y1)) > limit) return false;
        // XRGB under a clear fill: the solid run here can end a pixel off from `solidSpan`'s. A
        // solid pixel is left alone and one blended alone gets the alpha byte XRGB doesn't show,
        // so only that byte would differ; the old path keeps it byte for byte.
        if (fill.a == 0 and c.format == .xrgb8888) return false;
        const n: i32 = @intCast(outer.width());
        const m: i32 = @intCast(outer.height());
        if (2 * @as(i64, area.width()) + 64 < n or 2 * @as(i64, area.height()) + 64 < m) return false;
        const left = outer.x0;
        const top = outer.y0;
        const xm = left + @divFloor(n + 1, 2); // the left half, with the middle column when n is odd
        const ym = top + @divFloor(m + 1, 2);
        const mirror_x = outer.x0 + outer.x1 - 1;
        const mirror_y = outer.y0 + outer.y1 - 1;
        // Out here: ReleaseSafe fills an `undefined` array with 0xaa wherever it is declared, and per
        // row that was a tenth of a circle's time.
        var buf: [64]Edge = undefined;
        const two = bw > 0 and inks.bottom != null;
        var paints: Paints = .{ .fill = .init(fill, c.tone), .edge = .init(if (bw > 0) inks.at(@intCast(area.y0)) else Premul.zero, c.tone) };
        var below = paints.edge.color;
        // Between the corners a row is its border and its fill, and all of them are alike.
        const border: i32 = @intFromFloat(bw);
        const even = @trunc(bw) == bw and 2 * bw + 1 <= 2 * s.hw;
        const straight = @min(0, s.r - 0.5 - bw);
        // Only the rows of the top half that are, or mirror, a row of the area.
        const last_t = @min(ym, @max(area.y1, mirror_y + 1 - area.y0));
        var t = @max(top, @min(area.y0, mirror_y + 1 - area.y1));
        while (t < last_t) : (t += 1) {
            const rows: [2]?usize = .{
                if (t >= area.y0 and t < area.y1) @intCast(t) else null,
                if (mirror_y - t != t and mirror_y - t >= area.y0 and mirror_y - t < area.y1) @intCast(mirror_y - t) else null,
            };
            if (rows[0] == null and rows[1] == null) continue;
            if (two) {
                if (rows[0]) |y| paints.edge.color = inks.at(y);
                if (rows[1]) |y| below = inks.at(y);
            } else below = paints.edge.color;
            const colors = [2]Premul{ paints.edge.color, below };
            const py = @as(f32, @floatFromInt(t)) + 0.5;
            const qy = @abs(py - s.cy) - (s.hh - s.r);
            if (even and qy <= straight) {
                for (rows, colors) |maybe, color| if (maybe) |y| {
                    c.stretch(y, area, left, left + border, color);
                    c.stretch(y, area, left + border, outer.x1 - border, fill);
                    c.stretch(y, area, outer.x1 - border, outer.x1, color);
                };
                continue;
            }
            const corner_row = qy > 0 and s.r > 0;
            var count: usize = 0;
            var x = left;
            var mid = xm;
            var middle: ?Share = null; // null: solid fill
            var found = false;
            if (corner_row) if (corner) |k| {
                const row_ = &k.rows[@intCast(t - top)];
                for (row_.first..row_.end) |i| {
                    buf[count] = .{ .x = left + @as(i32, @intCast(i)), .part = row_.parts[i] };
                    count += 1;
                }
                x += row_.end;
                if (row_.solid) {
                    mid = x;
                    found = true;
                }
            };
            if (!found) {
                // On corner rows the solid run is taken only where `solidSpan` would take it, with
                // its margin: there the run inside the curve is one run (see `solidSpan`).
                var deep = 0.5 + bw;
                var solid_ok = true;
                if (corner_row) {
                    deep = bw + s.cornerDepth();
                    solid_ok = s.solidRow(qy, deep);
                }
                // `distance` takes its straight branch, and gives the same value, from the first
                // column with `qx <= flat_q` to its mirror.
                const flat_q = @min(qy, 0);
                if (s.e == 2 and corner_row and x == left) {
                    // A circle's cover starts near where `coverSpan` estimates; pixels further out
                    // than an uncovered one are uncovered (`coverSpan`).
                    const outer_r = s.r + diagonal;
                    const reach = s.hw - s.r + @sqrt(@max(outer_r * outer_r - qy * qy, 0));
                    const est = @ceil(s.cx - reach - 0.5);
                    x = if (est <= @as(f32, @floatFromInt(left))) left else if (est >= @as(f32, @floatFromInt(xm))) xm else @intFromFloat(est);
                    while (x > left and s.distance(@as(f32, @floatFromInt(x - 1)) + 0.5, py) < diagonal) x -= 1;
                }
                while (x < xm) : (x += 1) {
                    const px = @as(f32, @floatFromInt(x)) + 0.5;
                    const qx = @abs(px - s.cx) - (s.hw - s.r);
                    const at = s.near(px, py, bw);
                    if (solid_ok and at.d <= -deep) {
                        mid = x;
                        break;
                    }
                    if (qx <= flat_q) {
                        mid = x;
                        middle = .of(at, bw);
                        break;
                    }
                    const part: Share = .of(at, bw);
                    if (part.cover == 0) continue;
                    buf[count] = .{ .x = x, .part = part };
                    count += 1;
                    if (count == buf.len) {
                        c.edgesOf(rows, area, mirror_x, buf[0..count], &paints, colors, two);
                        count = 0;
                    }
                }
            }
            c.edgesOf(rows, area, mirror_x, buf[0..count], &paints, colors, two);
            // The middle, from `mid` to its mirror.
            const lo = @max(mid, area.x0);
            const hi = @min(mirror_x + 1 - mid, area.x1);
            if (lo < hi) for (rows, colors) |maybe, color| if (maybe) |y| {
                if (middle) |at| {
                    c.blendPartSpan(y, @intCast(lo), @intCast(hi), at.color(fill, color), at.cover);
                } else c.blendSpan(y, @intCast(lo), @intCast(hi), fill);
            };
        }
        return true;
    }

    /// The columns from `x0` to `x1` of a row, as far as they are in `area`.
    fn stretch(c: *Canvas, y: usize, area: DeviceRect, x0: i32, x1: i32, color: Premul) void {
        const from = @max(x0, area.x0);
        const to = @min(x1, area.x1);
        if (from < to) c.blendSpan(y, @intCast(from), @intCast(to), color);
    }

    /// A pixel of a box's edge.
    const Edge = struct { x: i32, part: Share };

    /// The two colours a box has.
    const Paints = struct {
        fill: Ink,
        edge: Ink,

        /// The ink of a pixel of which the box has a part: one of the two, or both `mixed`.
        inline fn at(paints: *const Paints, part: Share, tone: Tone, mixed: *Ink) *const Ink {
            if (part.inner == 0) return &paints.edge;
            if (part.inner == 255) return &paints.fill;
            mixed.* = .init(part.color(paints.fill.color, paints.edge.color), tone);
            return mixed;
        }
    };

    /// `edgesAt`, the lower row with a border of its own colour if it has one.
    fn edgesOf(c: *Canvas, rows: [2]?usize, area: DeviceRect, mirror_x: i32, edges: []const Edge, paints: *Paints, colors: [2]Premul, two: bool) void {
        if (edges.len == 0) return;
        if (!two) return c.edgesAt(rows, area, mirror_x, edges, paints);
        paints.edge = .init(colors[0], c.tone);
        c.edgesAt(.{ rows[0], null }, area, mirror_x, edges, paints);
        paints.edge = .init(colors[1], c.tone);
        c.edgesAt(.{ null, rows[1] }, area, mirror_x, edges, paints);
    }

    /// Blends each edge pixel at its column and the mirrored one, on both rows. `edges` run left
    /// to right in the left half, so the clip is checked for the run, not for each pixel.
    fn edgesAt(c: *Canvas, rows: [2]?usize, area: DeviceRect, mirror_x: i32, edges: []const Edge, paints: *const Paints) void {
        const first = edges[0].x;
        const last = edges[edges.len - 1].x;
        const in_clip = first >= area.x0 and mirror_x - first < area.x1 and mirror_x - last > last;
        if (in_clip and rows[0] != null and rows[1] != null) {
            // The usual case: all four mirrored pixels drawn, one 4-lane blend for the four.
            const up = c.row(rows[0].?);
            const down = c.row(rows[1].?);
            for (edges) |e| {
                const a: usize = @intCast(e.x);
                const b: usize = @intCast(mirror_x - e.x);
                if (e.part.cover < 255) {
                    // Outside the solid part a box has one colour, its border's or its own.
                    var mixed: Ink = undefined;
                    const ink = paints.at(e.part, c.tone, &mixed);
                    if (ink.color.a == 0) continue;
                    var four: [4]u32 = .{ up[a], up[b], down[a], down[b] };
                    switch (c.format) {
                        inline else => |f| inkStep(4, false, false, f, &four, @splat(e.part.cover), ink),
                    }
                    up[a] = four[0];
                    up[b] = four[1];
                    down[a] = four[2];
                    down[b] = four[3];
                    continue;
                }
                const color = e.part.color(paints.fill.color, paints.edge.color);
                const p = color.pixel();
                if (color.a == 255) {
                    up[a] = p;
                    up[b] = p;
                    down[a] = p;
                    down[b] = p;
                    continue;
                }
                const out = overQuad(c.format, .{ up[a], up[b], down[a], down[b] }, @bitCast(@as(Quad, @splat(p))));
                up[a] = out[0];
                up[b] = out[1];
                down[a] = out[2];
                down[b] = out[3];
            }
            return;
        }
        for (rows) |maybe| if (maybe) |y| {
            const line = c.row(y);
            for (edges) |e| {
                const mx = mirror_x - e.x;
                if (in_clip or (e.x >= area.x0 and e.x < area.x1)) c.blendShare(&line[@intCast(e.x)], e.part, paints);
                if (in_clip or (mx != e.x and mx >= area.x0 and mx < area.x1)) c.blendShare(&line[@intCast(mx)], e.part, paints);
            }
        };
    }

    /// A circle of `radius` logical pixels around (`cx`, `cy`), drawn there and not on the nearest whole pixels as a
    /// box is: circles around one point fit into one another.
    pub fn circle(c: *Canvas, cx: f32, cy: f32, radius: f32, fill: Color) void {
        c.boxBetween(.{ .x = cx - radius, .y = cy - radius, .w = 2 * radius, .h = 2 * radius }, .{
            .radius = radius,
            .exponent = circle_exponent,
            .fill = fill,
        }, null);
    }

    /// The device pixels a shadow can touch, of a box that rests or moves.
    pub fn shadowBounds(c: *const Canvas, rect: Rect, sh: Shadow) DeviceRect {
        const cast: Cast = .of(sh, c.scale);
        if (rect.isEmpty() or cast.hidden()) return .{};
        const d = rect.snap(c.scale);
        // A box that moves is up to half a pixel from where it would rest.
        const reach = cast.reach() + 1;
        const r: DeviceRect = .{
            .x0 = d.x0 +| geom.toInt(@floor(cast.dx - reach)),
            .y0 = d.y0 +| geom.toInt(@floor(cast.dy - reach)),
            .x1 = d.x1 +| geom.toInt(@ceil(cast.dx + reach)),
            .y1 = d.y1 +| geom.toInt(@ceil(cast.dy + reach)),
        };
        return if (r.isEmpty()) .{} else r;
    }

    /// The device row in the middle of the shadow of a box that rests.
    pub fn shadowMiddle(c: *const Canvas, rect: Rect, sh: Shadow) f32 {
        const d = rect.snap(c.scale);
        return @as(f32, @floatFromInt(d.y0)) + @as(f32, @floatFromInt(d.height())) / 2 + Cast.of(sh, c.scale).dy;
    }

    /// Whether this shadow can be replayed in small clips without rebuilding the mask.
    /// A hint only. Another painter can use or evict the mask before the next draw.
    pub fn shadowCached(c: *const Canvas, rect: Rect, style: BoxStyle, sh: Shadow) bool {
        if (rect.isEmpty()) return false;
        const cache = c.tryCache() orelse return false;
        defer c.doneWith(cache);
        const owner = c.shapeOf(rect, style.radius, style.exponent);
        const short = ShadowTiles.keyOf(c.shadowBounds(rect, sh), owner, .of(.of(sh, c.scale), owner, style.solid())) orelse return false;
        return cache.shadows.find(short.key) != null;
    }

    /// A soft shadow outside the box `rect` (with corners `radius`, `exponent`), as CSS `box-shadow`
    /// draws one: a Gaussian blur of the box, worked out per pixel from the error function (no blur
    /// pass), and left out under the box itself so see-through glass doesn't show it. For a box that is painted over
    /// it, `shadowOf` meets its edge without a seam.
    pub fn shadow(c: *Canvas, rect: Rect, radius: f32, exponent: f32, sh: Shadow) void {
        const timer = meter.start();
        defer meter.finish(.shadow, timer);
        c.shadowAround(rect, c.shapeOf(rect, radius, exponent), 0, sh);
    }

    /// The shadow of a box that `box` paints next with `style`.
    pub fn shadowOf(c: *Canvas, rect: Rect, style: BoxStyle, sh: Shadow) void {
        c.shadowAround(rect, c.shapeOf(rect, style.radius, style.exponent), style.solid(), sh);
    }

    fn shadowAround(c: *Canvas, rect: Rect, owner: Shape, solid: u2, sh: Shadow) void {
        const p = sh.color.premultiplied();
        if (p.a == 0 or rect.isEmpty()) return;
        const cast: Cast = .of(sh, c.scale);
        if (cast.hidden()) return;
        const bounds_rect = c.shadowBounds(rect, sh);
        const area = c.bounds(bounds_rect);
        if (area.isEmpty()) return;
        const blurred: Blurred = .of(cast, owner, solid);
        if (blurred.hw <= 0 or blurred.hh <= 0) return;
        const kept = ShadowTiles.keyOf(bounds_rect, owner, blurred);
        if (kept) |*short| if (c.tryCache()) |cache| {
            defer c.doneWith(cache);
            if (cache.shadows.paint(c, bounds_rect, area, short, p)) return;
        };
        // This strip will be painted again.
        if (c.split) |split| if (split.missed.load(.monotonic)) return;
        // Worked out as a mask is, from the short box: then a pixel is the same whether there was a mask or not.
        const short: ShadowTiles.Short = kept orelse .{ .key = .{ .owner = owner, .blur = blurred, .w = 0, .h = 0 }, .columns = 0, .rows = 0 };
        const from: [2]i32 = if (kept != null) .{ bounds_rect.x0, bounds_rect.y0 } else .{ 0, 0 };
        const key = &short.key;
        const fold_x = if (kept != null) key.across().first else 0;
        const fold_y = if (kept != null) key.down().first else 0;
        const x0: usize = @intCast(area.x0 - from[0]);
        const x1: usize = @intCast(area.x1 - from[0]);
        const y0: usize = @intCast(area.y0 - from[1]);
        const pixels: usize = @intCast(area.x0);
        for (y0..@as(usize, @intCast(area.y1 - from[1]))) |y| {
            const row_y = if (y <= fold_y) y else @max(fold_y, y - @min(y, short.rows));
            const py = @as(f32, @floatFromInt(row_y)) + 0.5;
            const shade = key.blur.row(py);
            if (shade.kind == .none) continue;
            const dst = c.row(@intCast(@as(i32, @intCast(y)) + from[1]))[pixels..][0 .. x1 - x0];
            // Under the box nothing is drawn: skip its solid middle, most of a window's shadow area.
            var under = key.owner.solidSpan(py, 0, 0, @max(key.w, x1));
            if (kept != null and under[0] < under[1]) {
                // It goes over the fold where the box has a middle.
                if (under[0] > fold_x) under[0] += short.columns;
                if (under[1] > fold_x) under[1] += short.columns;
            }
            for ([2][2]usize{ .{ x0, std.math.clamp(under[0], x0, x1) }, .{ std.math.clamp(under[1], x0, x1), x1 } }) |part| {
                var x = part[0];
                while (x < part[1]) {
                    const middle = x >= fold_x and x < fold_x + short.columns;
                    const end = if (middle) @min(part[1], fold_x + short.columns) else if (x < fold_x) @min(part[1], fold_x) else part[1];
                    const column = if (x < fold_x) x else if (middle) fold_x else x - short.columns;
                    var values: [256]f32 = undefined;
                    const n = @min(values.len, end - x);
                    key.blur.beside(&key.owner, &shade, column, py, values[0..if (middle) 1 else n]);
                    if (middle) @memset(values[1..n], values[0]);
                    coverRow(c.format, dst[x - x0 ..][0..n], values[0..n], p);
                    x += n;
                }
            }
        }
    }

    /// A linear gradient inside a box shape. A gentle one has fewer colours than rows, so plain
    /// rounding would show stripes: each pixel's rounding follows its place in a fixed 8 × 8
    /// pattern instead (`Ramp`), which the eye takes for the colours in between.
    pub fn gradient(c: *Canvas, g: Gradient) void {
        if (g.stop_count == 0) return;
        const outer = g.rect.snap(c.scale);
        const area = c.bounds(outer);
        if (area.isEmpty()) return;
        const shape = Shape.init(outer, c.scale.px(g.radius), g.exponent);
        const ramp: Ramp = .init(outer, g);
        for (@intCast(area.y0)..@intCast(area.y1)) |y| {
            const py = @as(f32, @floatFromInt(y)) + 0.5;
            // The straight part between two rounded corners may be solid
            // even when the row reaches the top or bottom of the shape.
            var solid = shape.solidSpan(py, 0, @intCast(area.x0), @intCast(area.x1));
            if (solid[0] == solid[1]) {
                const flat = shape.flatSpan(py, @intCast(area.x0), @intCast(area.x1));
                if (flat[0] < flat[1] and shape.near(@as(f32, @floatFromInt(flat[0])) + 0.5, py, 0).cover(0) >= 1) solid = flat;
            }
            const row_ = ramp.row(y);
            const pixels = c.row(y);
            var x: usize = @intCast(area.x0);
            // What the shape covers of the pixels up to `known`.
            var covers: [lanes]f32 = undefined;
            var known = x;
            while (x < area.x1) {
                const covered = x >= solid[0] and x < solid[1];
                // Steps start on the pattern's first column.
                if (covered and x % Ramp.step == 0) {
                    const part = ramp.partOf(row_.at(x));
                    const n = ramp.stepsLeft(row_, x, part, solid[1]) * Ramp.step;
                    if (n > 0) {
                        ramp.steps(c.format, pixels[x..][0..n], row_, x, part);
                        x += n;
                        continue;
                    }
                }
                if (!covered and x >= known) {
                    covers = shape.coverStep(x, py);
                    known = x + lanes;
                }
                const cover = if (covered) 1 else covers[x + lanes - known];
                if (cover > 0) {
                    const p = ramp.colour(row_, x);
                    if (p.a != 0) c.blendPart(x, y, p, color_mod.byte(cover));
                }
                x += 1;
            }
        }
    }

    /// A path as `style` says: what a `List`'s `path` draws. The points, `view` and `ends` are as in `path`.
    pub fn symbol(c: *Canvas, rect: Rect, view: [2]f32, points: []const [2]f32, ends: []const u32, style: PathStyle) void {
        c.symbolPart(rect, view, points, ends, style, .both);
    }

    /// What `symbolPart` draws.
    pub const SymbolPart = enum { both, fill, stroke };

    /// `symbol`, or only its fill or its stroke, each where it is in the whole.
    pub fn symbolPart(c: *Canvas, rect: Rect, view: [2]f32, points: []const [2]f32, ends: []const u32, style: PathStyle, which: SymbolPart) void {
        const filled = !style.fill.isClear() and which != .stroke;
        if (!(style.sharp > 0)) {
            if (filled) c.path(rect, view, points, ends, style.fill);
            if (!style.stroke.isClear() and which != .fill) c.stroke(rect, view, points, ends, style.closed, style.stroke_width, style.stroke);
            return;
        }
        if (!(view[0] > 0 and view[1] > 0)) return;
        const full = rect.cover(c.scale, style.reach(c.scale));
        if (c.bounds(full).isEmpty()) return;
        const stroked = !style.stroke.isClear() and style.stroke_width > 0;
        const width = if (stroked) style.stroke_width * c.scale.factor() else 0;
        const m = mapping(c, rect, view, full).sharpened(points, ends, style.closed or !stroked, width, @min(style.sharp * 2, 1));
        if (filled) c.fillMapped(full, m, points, ends, style.fill);
        if (stroked and which != .fill) c.strokeMapped(full, m, points, ends, style.closed, (width + (wholeWidth(width) - width) * std.math.clamp(style.sharp * 2 - 1, 0, 1)) / 2, style.stroke);
    }

    /// A filled path. `points` are in a `view[0]` × `view[1]` box drawn into the logical `rect`;
    /// `ends[i]` is where contour `i` ends in `points` (each contour closes itself). Overlaps join
    /// (non-zero).
    pub fn path(c: *Canvas, rect: Rect, view: [2]f32, points: []const [2]f32, ends: []const u32, fill: Color) void {
        if (!(view[0] > 0 and view[1] > 0)) return;
        const full = rect.cover(c.scale, 1);
        c.fillMapped(full, mapping(c, rect, view, full), points, ends, fill);
    }

    fn fillMapped(c: *Canvas, full: DeviceRect, m: Mapping, points: []const [2]f32, ends: []const u32, fill: Color) void {
        const p = fill.premultiplied();
        if (p.a == 0) return;
        // Rasterise from the whole path's corner, not the clipped part's, so a clipped redraw gives the
        // same coverage as a full one.
        const area = c.bounds(full);
        if (area.isEmpty()) return;
        const ink: Ink = .init(p, c.tone);
        if (full.width() <= Scratch.side and full.height() <= Scratch.side) return c.fillTile(full, full, area, m, points, ends, &ink);
        // A big one a square at a time, from the shape's own corner, so that its pixels are the same wherever the
        // redrawn part is.
        const all = reachOf(full, m, points, ends) orelse return;
        const seen = area.meet(all);
        if (seen.isEmpty()) return;
        const side = Scratch.side;
        var y0 = all.y0 + @divFloor(seen.y0 - all.y0, side) * side;
        while (y0 < seen.y1) : (y0 += side) {
            var x0 = all.x0 + @divFloor(seen.x0 - all.x0, side) * side;
            while (x0 < seen.x1) : (x0 += side) {
                const tile: DeviceRect = .{ .x0 = x0, .y0 = y0, .x1 = @min(x0 + side, all.x1), .y1 = @min(y0 + side, all.y1) };
                c.fillTile(full, tile, seen.meet(tile), m, points, ends, &ink);
            }
        }
    }

    /// The part `area` of a filled path, rasterised for the square `tile`, though only its rows that are needed. The points are
    /// mapped from `full`'s corner.
    fn fillTile(c: *Canvas, full: DeviceRect, tile: DeviceRect, area: DeviceRect, m: Mapping, points: []const [2]f32, ends: []const u32, ink: *const Ink) void {
        if (area.isEmpty()) return;
        const off: [2]f32 = .{ @floatFromInt(tile.x0 - full.x0), @floatFromInt(tile.y0 - full.y0) };
        const w: usize = tile.width();
        const h: usize = tile.height();
        const rows: [2]usize = .{ @intCast(area.y0 - tile.y0), @intCast(area.y1 - tile.y0) };
        const cov = c.scratch.mask[0 .. w * h];
        @memset(cov[w * rows[0] .. w * rows[1]], 0);
        // The contours of an icon can lie over each other, or meet: counted finely, where there is room for it.
        var r: raster.Raster = .initRows(&c.scratch.acc, w, h, ends.len > 1 and @max(w, h) <= Scratch.fine_side, rows);
        var start: usize = 0;
        for (ends) |end_raw| {
            const end = @min(end_raw, points.len);
            if (end <= start) continue;
            const contour = points[start..end];
            const first = m.apply(contour[0]);
            var from = first;
            for (0..contour.len) |i| {
                const to = if (i + 1 < contour.len) m.apply(contour[i + 1]) else first;
                r.line(.{ from[0] - off[0], from[1] - off[1] }, .{ to[0] - off[0], to[1] - off[1] });
                from = to;
            }
            start = end;
        }
        r.finish(cov);
        c.blendMask(tile, area, cov, ink);
    }

    /// The part of `full` that a path's points reach. Null when there is none.
    fn reachOf(full: DeviceRect, m: Mapping, points: []const [2]f32, ends: []const u32) ?DeviceRect {
        const used = if (ends.len == 0) 0 else @min(ends[ends.len - 1], points.len);
        var lo: [2]f32 = @splat(std.math.inf(f32));
        var hi: [2]f32 = @splat(-std.math.inf(f32));
        for (points[0..used]) |raw| {
            const at = m.apply(raw);
            for (0..2) |i| {
                lo[i] = @min(lo[i], at[i]);
                hi[i] = @max(hi[i], at[i]);
            }
        }
        for (&lo, &hi, [2]u32{ full.width(), full.height() }) |*a, *b, side| {
            a.* = @floor(@max(a.*, 0));
            b.* = @ceil(@min(b.*, @as(f32, @floatFromInt(side))));
            if (!(b.* > a.*)) return null;
        }
        return .{ .x0 = full.x0 + geom.toInt(lo[0]), .y0 = full.y0 + geom.toInt(lo[1]), .x1 = full.x0 + geom.toInt(hi[0]), .y1 = full.y0 + geom.toInt(hi[1]) };
    }

    /// Strokes the contours of a path `width` logical pixels wide, with round ends and joins
    /// (distance to the nearest segment, as lull and tape draw their icons). `closed` joins each
    /// contour's last point to its first.
    pub fn stroke(c: *Canvas, rect: Rect, view: [2]f32, points: []const [2]f32, ends: []const u32, closed: bool, width: f32, color: Color) void {
        if (!(view[0] > 0 and view[1] > 0) or !(width > 0)) return;
        const half = width * c.scale.factor() / 2;
        const full = rect.cover(c.scale, geom.toInt(@ceil(half)) + 1);
        // From the shape's own corner, so that its pixels are the same wherever it is.
        c.strokeMapped(full, mapping(c, rect, view, full), points, ends, closed, half, color);
    }

    fn strokeMapped(c: *Canvas, full: DeviceRect, m: Mapping, points: []const [2]f32, ends: []const u32, closed: bool, half: f32, color: Color) void {
        const p = color.premultiplied();
        if (p.a == 0) return;
        const area = c.bounds(full);
        if (area.isEmpty()) return;
        const ink: Ink = .init(p, c.tone);
        // The segments in device pixels, once per call rather than once per pixel. A long line's, a chart's, go
        // where a filled path would.
        var buf: [max_stroke_segments]StrokeSegment = undefined;
        const segs = strokeSegments(m, points, ends, closed, half, &buf) orelse
            strokeSegments(m, points, ends, closed, half, c.scratch.segments()) orelse return strokePlain(c, full, m, points, ends, closed, half, color);
        const runs = segs.len > 0 and segs[segs.len - 1].run > 0;
        // The part of the canvas in the shape's own pixels, some rows at a time.
        const left: u32 = @intCast(area.x0 - full.x0);
        const wide = area.width();
        const top: u32 = @intCast(area.y0 - full.y0);
        var x: u32 = 0;
        while (x < wide) : (x += StrokeTile.side) {
            const w = @min(wide - x, StrokeTile.side);
            const rows = StrokeTile.rowsFor(w);
            var y: u32 = 0;
            while (y < area.height()) : (y += rows) {
                const h = @min(area.height() - y, rows);
                var tile: StrokeTile = .init(c.scratch, left + x, top + y, w, h, half, runs);
                for (segs) |*sg| tile.add(sg);
                for (0..h) |i| {
                    var cov: [StrokeTile.side + lanes]u8 = undefined;
                    const from, const to = tile.covers(i, &cov, half);
                    if (from < to) inkRow(c.format, c.row(@intCast(@as(u32, @intCast(area.y0)) + y + i))[@as(u32, @intCast(area.x0)) + x ..][from..to], cov[from..to], &ink);
                }
            }
        }
    }

    /// `stroke` the plain way: every segment for every pixel. For paths with more segments than there
    /// is room for, or points very far out, and what the tests hold `stroke` to.
    fn strokePlain(c: *Canvas, full: DeviceRect, m: Mapping, points: []const [2]f32, ends: []const u32, closed: bool, half: f32, color: Color) void {
        const p = color.premultiplied();
        const area = c.bounds(full);
        if (p.a == 0 or area.isEmpty()) return;
        const ink: Ink = .init(p, c.tone);
        for (@intCast(area.y0)..@intCast(area.y1)) |y| for (@intCast(area.x0)..@intCast(area.x1)) |x| {
            const px = @as(f32, @floatFromInt(@as(i32, @intCast(x)) - full.x0)) + 0.5;
            const py = @as(f32, @floatFromInt(@as(i32, @intCast(y)) - full.y0)) + 0.5;
            var nearest: Meeting(f32) = .{};
            var walk: StrokeWalk = .{ .m = m, .points = points, .ends = ends, .closed = closed, .half = half };
            while (walk.next()) |sg| nearest.take(&sg, px, py);
            inkRow(c.format, c.row(y)[x..][0..1], &.{color_mod.byte(nearest.cover(half))}, &ink);
        };
    }

    /// Blends a coverage mask over the canvas in one colour: glyphs and icons. The mask is `w` × `h`
    /// bytes, `stride` bytes per row, its top-left at device pixel (`x`, `y`).
    pub fn mask(c: *Canvas, x: i32, y: i32, w: u32, h: u32, cov: []const u8, stride: usize, color: Premul) void {
        if (color.a == 0) return;
        const dest = DeviceRect.sized(x, y, @intCast(w), @intCast(h));
        const area = c.bounds(dest);
        if (area.isEmpty()) return;
        if (area.x0 == dest.x0 and area.x1 == dest.x1 and
            c.glyph(area, cov[@as(usize, @intCast(area.y0 - y)) * stride ..], stride, &color)) return;
        const x0: usize = @intCast(area.x0 - x);
        for (@intCast(area.y0)..@intCast(area.y1)) |py| {
            const src = cov[@as(usize, @intCast(@as(i32, @intCast(py)) - y)) * stride + x0 ..][0..area.width()];
            maskRow(c.format, c.row(py)[@intCast(area.x0)..@intCast(area.x1)], src, color);
        }
    }

    /// `mask` for a letter: `ink` corrects its edges for what is under them.
    pub fn letter(c: *Canvas, x: i32, y: i32, w: u32, h: u32, cov: []const u8, stride: usize, ink: *const Ink) void {
        if (ink.color.a == 0) return;
        const dest = DeviceRect.sized(x, y, @intCast(w), @intCast(h));
        const area = c.bounds(dest);
        if (area.isEmpty()) return;
        if (area.x0 == dest.x0 and area.x1 == dest.x1 and
            c.glyph(area, cov[@as(usize, @intCast(area.y0 - y)) * stride ..], stride, ink)) return;
        const x0: usize = @intCast(area.x0 - x);
        for (@intCast(area.y0)..@intCast(area.y1)) |py| {
            const src = cov[@as(usize, @intCast(@as(i32, @intCast(py)) - y)) * stride + x0 ..][0..area.width()];
            inkRow(c.format, c.row(py)[@intCast(area.x0)..@intCast(area.x1)], src, ink);
        }
    }

    /// `mask` for one that isn't cut left or right, whole vector steps at a time: a step that reaches past the
    /// mask's right edge has a coverage of 0 there, which leaves those pixels as they are. A letter
    /// is about one step and a bit wide, so blending the bit a pixel at a time took most of its
    /// time. Returns false (and draws nothing) when a step would reach past the clip.
    /// `ink` is a `*const Premul` or a `*const Ink`.
    fn glyph(c: *Canvas, area: DeviceRect, cov: []const u8, stride: usize, ink: anytype) bool {
        const w: usize = area.width();
        // Whole steps, and half of one when that is enough for the rest.
        const rest = w % lanes;
        const wide = if (rest == 0) w else if (rest <= half_lanes) w - rest + half_lanes else w - rest + lanes;
        const x: usize = @intCast(area.x0);
        if (wide > 8 * lanes or x + wide > @min(@as(usize, @intCast(c.clip.x1)), c.width)) return false;
        const at = @as(usize, @intCast(area.y0)) * c.stride + x;
        const rows = area.height();
        switch (c.format) {
            inline else => |format| if (@TypeOf(ink) != *const Ink) switch (ink.a == 255) {
                inline else => |solid| glyphRows(format, c.pixels[at..], c.stride, rows, cov, stride, w, wide, ink, solid, false),
            } else if (ink.color.a != 255) {
                glyphRows(format, c.pixels[at..], c.stride, rows, cov, stride, w, wide, ink, false, false);
            } else switch (ink.lifts()) {
                inline else => |lifts| glyphRows(format, c.pixels[at..], c.stride, rows, cov, stride, w, wide, ink, true, lifts),
            },
        }
        return true;
    }

    /// `full`'s coverage, at most `Scratch.side` wide, on the part `area` of it.
    fn blendMask(c: *Canvas, full: DeviceRect, area: DeviceRect, m: []const f32, ink: *const Ink) void {
        const w = full.width();
        const mx: usize = @intCast(area.x0 - full.x0);
        var buf: [Scratch.side]u8 = undefined;
        for (@intCast(area.y0)..@intCast(area.y1)) |y| {
            const my: usize = @intCast(@as(i32, @intCast(y)) - full.y0);
            const values = m[my * w + mx ..][0..area.width()];
            if (coverBytes(buf[0..values.len], values)) inkRow(c.format, c.row(y)[@intCast(area.x0)..@intCast(area.x1)], buf[0..values.len], ink);
        }
    }

    /// `image` for one made smaller, in either direction.
    fn shrunk(c: *Canvas, p: Pixels, area: DeviceRect, shape: Shape, fade: u8) void {
        var means: Means = undefined;
        var x0: usize = @intCast(area.x0);
        while (x0 < area.x1) : (x0 += Means.most) {
            const x1 = @min(x0 + Means.most, @as(usize, @intCast(area.x1)));
            means.prepare(p, x0, x1);
            for (@intCast(area.y0)..@intCast(area.y1)) |y| {
                const py = @as(f32, @floatFromInt(y)) + 0.5;
                const from, const to = if (shape.r > 0) shape.coverSpan(py, x0, x1) else .{ x0, x1 };
                if (from >= to) continue;
                var buf: [Means.most]u32 = undefined;
                const src = buf[0 .. to - from];
                means.row(p, y, from - x0, src);
                if (p.ink) |ink| inOneInk(src, src, ink);
                const whole0, const whole1 = if (shape.r > 0) shape.solidSpan(py, 0, from, to) else .{ from, to };
                if (whole0 < whole1) fadedRow(c.format, c.row(y)[whole0..whole1], src[whole0 - from ..][0 .. whole1 - whole0], fade);
                for ([2][2]usize{ .{ from, @min(whole0, to) }, .{ @max(whole1, from), to } }) |part| {
                    var x = part[0];
                    while (x < part[1]) : (x += lanes) {
                        const n = @min(lanes, part[1] - x);
                        for (src[x - from ..][0..n], shape.coverStep(x, py)[0..n], x..) |pixel, cover, at| {
                            const one = Premul.fromPixel(pixel).scale(fade);
                            if (one.pixel() != 0) c.blendPart(at, y, one, color_mod.byte(cover));
                        }
                    }
                }
            }
        }
    }

    /// Draws `img` into the logical `rect`, its corners cut by a box shape, at `opacity`: copied when it is as big
    /// as that in device pixels, scaled when it isn't. Made bigger, it is drawn smoothly between its pixels (bilinear,
    /// in premultiplied space). Made smaller, each pixel is the mean of all it covers, so nothing thin goes missing;
    /// that reads all of the picture that is redrawn, each time. A replay with a `Smaller` does it once; `Fitted` does it once, and sharper.
    pub fn image(c: *Canvas, rect: Rect, radius: f32, exponent: f32, img: Image, opacity: f32) void {
        if (img.width == 0 or img.height == 0) return;
        const stride: usize = if (img.stride == 0) img.width else img.stride;
        if (img.pixels.len < stride * (img.height - 1) + img.width) return;
        const dest = img.place(rect, c.scale);
        const area = c.bounds(dest);
        if (area.isEmpty()) return;
        const shape = Shape.init(dest, c.scale.px(radius), exponent);
        const fade = color_mod.byte(opacity);
        if (fade == 0) return;
        const same = dest.width() == img.width and dest.height() == img.height;
        const ink = img.inkOf();
        if (same and !(radius > 0) and fade == 255 and ink == null) {
            // A square copy at full strength (lull's ring, 30 times a second): every pixel is
            // inside the box, so no shape and no scaling; opaque pixels are stored, others blended.
            for (@intCast(area.y0)..@intCast(area.y1)) |y| {
                const ly: usize = @intCast(@as(i32, @intCast(y)) - dest.y0);
                const lx0: usize = @intCast(area.x0 - dest.x0);
                const src = img.pixels[ly * stride + lx0 ..][0..area.width()];
                const dst = c.row(y)[@intCast(area.x0)..@intCast(area.x1)];
                overRow(c.format, dst, src);
            }
            return;
        }
        const pixels: Pixels = .{ .img = img, .stride = stride, .dest = dest, .same = same, .ink = ink };
        // A stretch of columns at a time: where each reads the picture is the same on every row.
        var columns: Columns = undefined;
        var x0: usize = @intCast(area.x0);
        if (dest.width() < img.width or dest.height() < img.height) return c.shrunk(pixels, area, shape, fade);
        while (x0 < area.x1) : (x0 += Columns.most) {
            const x1 = @min(x0 + Columns.most, @as(usize, @intCast(area.x1)));
            if (!same) columns.prepare(pixels, x0, x1);
            for (@intCast(area.y0)..@intCast(area.y1)) |y| {
                const py = @as(f32, @floatFromInt(y)) + 0.5;
                // Between these every pixel is whole, and drawn many at a time.
                const whole0, const whole1 = if (shape.r > 0) shape.solidSpan(py, 0, x0, x1) else .{ x0, x1 };
                if (whole0 < whole1) {
                    var row_buf: [Columns.most]u32 = undefined;
                    const n = whole1 - whole0;
                    var src = if (same) pixels.rowOf(y)[pixels.across(whole0)..][0..n] else blk: {
                        columns.row(pixels, y, whole0 - x0, row_buf[0..n]);
                        break :blk row_buf[0..n];
                    };
                    if (ink) |v| {
                        inOneInk(row_buf[0..n], src, v);
                        src = row_buf[0..n];
                    }
                    fadedRow(c.format, c.row(y)[whole0..whole1], src, fade);
                }
                for ([2][2]usize{ .{ x0, whole0 }, .{ whole1, x1 } }) |part| {
                    var x = part[0];
                    while (x < part[1]) : (x += lanes) {
                        const n = @min(lanes, part[1] - x);
                        for (shape.coverStep(x, py)[0..n], x..) |cover, at| {
                            if (cover <= 0) continue;
                            var src = pixels.at(at, y);
                            if (fade < 255) src = src.scale(fade);
                            if (src.pixel() != 0) c.blendPart(at, y, src, color_mod.byte(cover));
                        }
                    }
                }
            }
        }
    }
};

/// A picture as it lies on the canvas: what each device pixel of `dest` shows of it.
const Pixels = struct {
    img: Image,
    stride: usize,
    dest: DeviceRect,
    /// Drawn at its own size: nothing to scale.
    same: bool,
    /// The one colour it is drawn in, if it is.
    ink: ?Premul,

    /// Row `y` of the canvas in a picture drawn at its own size.
    fn rowOf(p: Pixels, y: usize) []const u32 {
        return p.img.pixels[p.down(y) * p.stride ..][0..p.img.width];
    }
    fn down(p: Pixels, y: usize) usize {
        return @intCast(@as(i32, @intCast(y)) - p.dest.y0);
    }
    fn across(p: Pixels, x: usize) usize {
        return @intCast(@as(i32, @intCast(x)) - p.dest.x0);
    }
    /// Where the centre of pixel `i` of `n` falls among `of` picture pixels.
    fn place(i: usize, of: u32, n: u32) f32 {
        const ratio = @as(f32, @floatFromInt(of)) / @as(f32, @floatFromInt(n));
        return std.math.clamp((@as(f32, @floatFromInt(i)) + 0.5) * ratio - 0.5, 0, @as(f32, @floatFromInt(of - 1)));
    }
    fn at(p: Pixels, x: usize, y: usize) Premul {
        const own = p.as(x, y);
        return if (p.ink) |ink| ink.scale(own.a) else own;
    }
    fn as(p: Pixels, x: usize, y: usize) Premul {
        if (p.same) return .fromPixel(p.rowOf(y)[p.across(x)]);
        return bilinear(p.img.pixels, p.stride, p.img.width, p.img.height, place(p.across(x), p.img.width, p.dest.width()), place(p.down(y), p.img.height, p.dest.height()));
    }
};

/// Where a stretch of columns reads a scaled picture: the two pixels each lies between, and how far
/// it is towards the second.
const Columns = struct {
    const most = 256;
    first: [most]u32,
    second: [most]u32,
    share: [most]f32,

    fn prepare(c: *Columns, p: Pixels, x0: usize, x1: usize) void {
        for (x0..x1, 0..) |x, i| {
            const fx = Pixels.place(p.across(x), p.img.width, p.dest.width());
            c.first[i] = @intFromFloat(fx);
            c.second[i] = @min(c.first[i] + 1, p.img.width - 1);
            c.share[i] = fx - @as(f32, @floatFromInt(c.first[i]));
        }
    }

    const at_once = 4;
    const Channels = @Vector(at_once * 4, f32);
    fn channels(row_px: []const u32, places: *const [at_once]u32) Channels {
        var w: @Vector(at_once, u32) = undefined;
        inline for (0..at_once) |i| w[i] = row_px[places[i]];
        return @floatFromInt(@as(@Vector(at_once * 4, u8), @bitCast(w)));
    }

    /// Row `y` of the canvas from column `from` of the stretch: what `bilinear` gives for each, the
    /// same operations in the same order on `at_once` pixels at a time.
    fn row(c: *const Columns, p: Pixels, y: usize, from: usize, out: []u32) void {
        const fy = Pixels.place(p.down(y), p.img.height, p.dest.height());
        const y0: usize = @intFromFloat(fy);
        const y1 = @min(y0 + 1, p.img.height - 1);
        const wy = fy - @as(f32, @floatFromInt(y0));
        const above = p.img.pixels[y0 * p.stride ..][0..p.img.width];
        const below = p.img.pixels[y1 * p.stride ..][0..p.img.width];
        const one: Channels = @splat(1);
        const down: Channels = @splat(wy);
        const spread: @Vector(at_once * 4, i32) = comptime placesOf(at_once);
        var i: usize = 0;
        while (i + at_once <= out.len) : (i += at_once) {
            const first = c.first[from + i ..][0..at_once];
            const second = c.second[from + i ..][0..at_once];
            const share: Channels = @shuffle(f32, @as(@Vector(at_once, f32), c.share[from + i ..][0..at_once].*), undefined, spread);
            const top = channels(above, first) * (one - share) + channels(above, second) * share;
            const bottom = channels(below, first) * (one - share) + channels(below, second) * share;
            const sum = top * (one - down) + bottom * down;
            const kept = @round(@min(@max(sum, @as(Channels, @splat(0))), @as(Channels, @splat(255))));
            out[i..][0..at_once].* = @as(@Vector(at_once, u32), @bitCast(@as(@Vector(at_once * 4, u8), @intFromFloat(kept))));
        }
        for (out[i..], from + i..) |*o, at| {
            o.* = blend4(above[c.first[at]], above[c.second[at]], below[c.first[at]], below[c.second[at]], c.share[at], wy);
        }
    }
};

/// The pixels of a picture that a stretch of columns covers, for one made smaller: each column is the mean of its
/// own, the first and the last of them only in part.
const Means = struct {
    const most = 256;
    spans: [most]Span,
    each: f32,

    const Sum = @Vector(4, f32);
    const Whole = @Vector(4, u32);

    const Span = struct {
        from: u32,
        /// How many lie between the first and the last.
        between: u32,
        first: f32,
        /// 0 where the first is the only one.
        last: f32,

        /// What pixel `i` of `n` takes from `of` pixels. When there are fewer of those, the two it lies between.
        fn at(i: usize, of: u32, n: u32) Span {
            if (of < n) {
                const place = Pixels.place(i, of, n);
                const part = place - @floor(place);
                return .{ .from = @intFromFloat(place), .between = 0, .first = 1 - part, .last = part };
            }
            const start = @as(u64, i) * of;
            const end = start + of;
            const from = start / n;
            const to = (end - 1) / n;
            const first = @as(f32, @floatFromInt(n - start % n)) / @as(f32, @floatFromInt(n));
            if (to == from) return .{ .from = @intCast(from), .between = 0, .first = 1, .last = 0 };
            return .{ .from = @intCast(from), .between = @intCast(to - from - 1), .first = first, .last = @as(f32, @floatFromInt(end - to * n)) / @as(f32, @floatFromInt(n)) };
        }
        fn share(of: u32, n: u32) f32 {
            return if (of < n) 1 else @as(f32, @floatFromInt(n)) / @as(f32, @floatFromInt(of));
        }
    };

    fn prepare(m: *Means, p: Pixels, x0: usize, x1: usize) void {
        for (m.spans[0 .. x1 - x0], x0..) |*s, x| s.* = .at(p.across(x), p.img.width, p.dest.width());
        m.each = Span.share(p.img.width, p.dest.width()) * Span.share(p.img.height, p.dest.height());
    }

    /// Row `y` of the canvas from column `from` of the stretch.
    fn row(m: *const Means, p: Pixels, y: usize, from: usize, out: []u32) void {
        var sums: [most]Sum = undefined;
        @memset(sums[0..out.len], @splat(0));
        const down: Span = .at(p.down(y), p.img.height, p.dest.height());
        m.add(p, down.from, down.first, from, sums[0..out.len]);
        for (0..down.between) |i| m.add(p, down.from + 1 + i, 1, from, sums[0..out.len]);
        if (down.last > 0) m.add(p, down.from + 1 + down.between, down.last, from, sums[0..out.len]);
        for (out, sums[0..out.len]) |*o, sum| {
            const mean: @Vector(4, u8) = @intFromFloat(@round(@min(sum * @as(Sum, @splat(m.each)), @as(Sum, @splat(255)))));
            o.* = @bitCast(mean);
        }
    }

    fn add(m: *const Means, p: Pixels, y: usize, weight: f32, from: usize, sums: []Sum) void {
        const line = p.img.pixels[y * p.stride ..][0..p.img.width];
        for (sums, m.spans[from..][0..sums.len]) |*sum, s| {
            var one = @as(Sum, @floatFromInt(channels(line[s.from]))) * @as(Sum, @splat(s.first));
            var whole: Whole = @splat(0);
            for (line[s.from + 1 ..][0..s.between]) |v| whole += channels(v);
            one += @floatFromInt(whole);
            if (s.last > 0) one += @as(Sum, @floatFromInt(channels(line[s.from + 1 + s.between]))) * @as(Sum, @splat(s.last));
            sum.* += one * @as(Sum, @splat(weight));
        }
    }

    fn channels(v: u32) Whole {
        return @as(@Vector(4, u8), @bitCast(v));
    }
};

/// `src` at the strength `fade`, then `over` `dst`. A clear pixel leaves the one under it as it was.
fn fadedRow(format: Format, dst: []u32, src: []const u32, fade: u8) void {
    std.debug.assert(dst.len == src.len);
    const strength: Wide = @splat(fade);
    var i: usize = 0;
    while (i + lanes <= dst.len) : (i += lanes) {
        var s: Bytes = @bitCast(load(src, i));
        if (fade < 255) s = mul255Bytes(s, strength);
        const d = load(dst, i);
        dst[i..][0..lanes].* = @select(u32, @as(Words, @bitCast(s)) != @as(Words, @splat(0)), overWords(format, d, s), d);
    }
    for (dst[i..], src[i..]) |*d, px| {
        const p: Premul = if (fade < 255) Premul.fromPixel(px).scale(fade) else .fromPixel(px);
        if (p.pixel() != 0) d.* = over(format, d.*, p);
    }
}

/// `ink` as much as each pixel of `src` covers. They may be the same row.
fn inOneInk(out: []u32, src: []const u32, ink: Premul) void {
    std.debug.assert(out.len == src.len);
    const all: Bytes = @bitCast(@as(Words, @splat(ink.pixel())));
    var i: usize = 0;
    while (i + lanes <= out.len) : (i += lanes) {
        const cover = @shuffle(u8, @as(Bytes, @bitCast(load(src, i))), undefined, alpha_to_pixel);
        out[i..][0..lanes].* = @bitCast(mul255Bytes(all, cover));
    }
    for (out[i..], src[i..]) |*o, px| o.* = ink.scale(@intCast(px >> 24)).pixel();
}

/// Premultiplied source-over, in either format. Saturating, so a pixel that isn't validly
/// premultiplied can't wrap.
pub fn over(format: Format, dst: u32, src: Premul) u32 {
    if (src.a == 255) return src.pixel() | if (format == .xrgb8888) @as(u32, 0xff000000) else 0;
    const keep: u8 = 255 - src.a;
    const d = Premul.fromPixel(dst);
    const out: Premul = .{
        .r = src.r +| color_mod.mul255(d.r, keep),
        .g = src.g +| color_mod.mul255(d.g, keep),
        .b = src.b +| color_mod.mul255(d.b, keep),
        .a = if (format == .xrgb8888) 255 else src.a +| color_mod.mul255(d.a, keep),
    };
    return out.pixel();
}

/// Pixels per step of the vector blends: 8 with AVX2, 4 with SSE2 or NEON. Zig 0.17 doesn't
/// vectorize loops by itself (knowledge bank, lesson 2026-12-11), so the hot loops say it. Each
/// gives exactly the bytes its plain version gives: the same integer arithmetic, and the same
/// float operations in the same order (Zig doesn't fuse or reorder them unless asked); the tests
/// compare them pixel for pixel.
const lanes = std.simd.suggestVectorLength(u32) orelse 4;
const Bytes = @Vector(lanes * 4, u8);
const Wide = @Vector(lanes * 4, u16);
const Words = @Vector(lanes, u32);
const Floats = @Vector(lanes, f32);
const PerPixel = @Vector(lanes, u8);

// A run of equal pixels can end with an overlapping store, unlike a blend.
// Keep every store within the slice, including on clipped and padded rows.
fn fillWords(line: []u32, pixel: u32) void {
    if (line.len < lanes) return @memset(line, pixel);
    const batch: Words = @splat(pixel);
    var i: usize = 0;
    while (i + 4 * lanes <= line.len) : (i += 4 * lanes) {
        // One bounds check for the four stores: in ReleaseSafe each slice of `line` checks its
        // own, which cost more than the stores themselves (2.2× fillWords' instructions).
        const chunk = line[i..][0 .. 4 * lanes];
        inline for (0..4) |j| chunk[j * lanes ..][0..lanes].* = batch;
    }
    while (i + lanes <= line.len) : (i += lanes) line[i..][0..lanes].* = batch;
    if (i < line.len) line[line.len - lanes ..][0..lanes].* = batch;
}

/// Shuffle masks: each pixel's alpha (byte 3 of its little-endian word) to all four of its bytes,
/// and one byte per pixel (a `PerPixel`) to all four bytes of that pixel.
const alpha_places: [lanes * 4]i32 = blk: {
    var m: [lanes * 4]i32 = undefined;
    for (&m, 0..) |*to, b| to.* = @intCast(b / 4 * 4 + 3);
    break :blk m;
};
const byte_places: [lanes * 4]i32 = placesOf(lanes);
fn placesOf(comptime n: comptime_int) [n * 4]i32 {
    var m: [n * 4]i32 = undefined;
    for (&m, 0..) |*to, b| to.* = @intCast(b / 4);
    return m;
}
/// Which of its pixel's four a byte is, and which pixel a byte is of when each pixel has eight.
const channel_places: [lanes * 4]i32 = blk: {
    var m: [lanes * 4]i32 = undefined;
    for (&m, 0..) |*to, b| to.* = @intCast(b % 4);
    break :blk m;
};
const twice_places: [lanes * 8]i32 = blk: {
    var m: [lanes * 8]i32 = undefined;
    for (&m, 0..) |*to, b| to.* = @intCast(b / 8);
    break :blk m;
};
const alpha_to_pixel: @Vector(lanes * 4, i32) = alpha_places;
const byte_to_pixel: @Vector(lanes * 4, i32) = byte_places;

/// `mul255` on every byte: `d * k / 255`, rounded the same way. Narrowed with `@truncate`, which
/// can't fail here and keeps ReleaseSafe from checking each lane.
fn mul255Bytes(d: Bytes, k: Wide) Bytes {
    return mul255Of(lanes * 4, d, k);
}
inline fn mul255Of(comptime n: comptime_int, d: @Vector(n, u8), k: @Vector(n, u16)) @Vector(n, u8) {
    const W = @Vector(n, u16);
    // The most this comes to is 255 * 255 + 128 + 254: it can't wrap.
    const t = @as(W, d) *% k +% @as(W, @splat(128));
    return @truncate((t +% (t >> @splat(8))) >> @splat(8));
}

/// `over` on `lanes` pixels at once: premultiplied `s` over `d`.
fn overWords(format: Format, d: Words, s: Bytes) Words {
    const keep = @as(Wide, @splat(255)) - @as(Wide, @shuffle(u8, s, undefined, alpha_to_pixel));
    const out: Words = @bitCast(s +| mul255Bytes(@bitCast(d), keep));
    return if (format == .xrgb8888) out | @as(Words, @splat(0xff000000)) else out;
}

/// `overWords` on 4 pixels: the four mirrored copies of one edge pixel of a box.
const Quad = @Vector(4, u32);
fn overQuad(format: Format, d: Quad, s: @Vector(16, u8)) Quad {
    return overAny(4, format, d, s);
}

/// `overWords` on `n` pixels, whatever the processor's own width.
inline fn overAny(comptime n: comptime_int, format: Format, d: @Vector(n, u32), s: @Vector(n * 4, u8)) @Vector(n, u32) {
    const to_pixel: @Vector(n * 4, i32) = comptime blk: {
        var m: [n * 4]i32 = undefined;
        for (&m, 0..) |*to, b| to.* = @intCast(b / 4 * 4 + 3);
        break :blk m;
    };
    const W = @Vector(n * 4, u16);
    const keep = @as(W, @splat(255)) - @as(W, @shuffle(u8, s, undefined, to_pixel));
    const out: @Vector(n, u32) = @bitCast(s +| mul255Of(n * 4, @bitCast(d), keep));
    return if (format == .xrgb8888) out | @as(@Vector(n, u32), @splat(0xff000000)) else out;
}

/// `color.byte` on every lane: 0 for NaN and below, 255 from 1 up, rounded between.
fn bytesOf(v: Floats) PerPixel {
    const zero: Floats = @splat(0);
    const kept = @select(f32, v > zero, @min(v, @as(Floats, @splat(1))), zero);
    @setRuntimeSafety(false); // 0 to 255, by the line above
    return @intFromFloat(@round(kept * @as(Floats, @splat(255))));
}

/// `color.byte` of each value. Whether any isn't 0.
pub fn coverBytes(out: []u8, values: []const f32) bool {
    std.debug.assert(out.len == values.len);
    var any: PerPixel = @splat(0);
    var i: usize = 0;
    while (i + lanes <= values.len) : (i += lanes) {
        const b = bytesOf(values[i..][0..lanes].*);
        out[i..][0..lanes].* = b;
        any |= b;
    }
    if (i < values.len) {
        var few: [lanes]f32 = @splat(0);
        for (values[i..], few[0 .. values.len - i]) |v, *f| f.* = v;
        const b: [lanes]u8 = bytesOf(few);
        for (out[i..], b[0 .. values.len - i]) |*o, v| o.* = v;
        any |= b;
    }
    return @reduce(.Or, any) != 0;
}

/// Loads `lanes` pixels. As words, then bitcast where bytes are wanted: straight from `[n]u32` to
/// bytes compiles to one byte insert per lane (lesson 2026-12-11 (later)).
fn load(row: []const u32, i: usize) Words {
    return row[i..][0..lanes].*;
}

/// `over` with one colour on a whole span. About 5x faster than the plain loop.
pub fn overSpan(format: Format, line: []u32, src: Premul) void {
    const s: Bytes = @bitCast(@as(Words, @splat(src.pixel())));
    var i: usize = 0;
    while (i + lanes <= line.len) : (i += lanes) line[i..][0..lanes].* = overWords(format, load(line, i), s);
    for (line[i..]) |*px| px.* = over(format, px.*, src);
}

/// `over` for a row of premultiplied pixels onto a row of the same length: each source pixel's
/// own alpha says how much of the destination shows through.
pub fn overRow(format: Format, dst: []u32, src: []const u32) void {
    std.debug.assert(dst.len == src.len);
    var i: usize = 0;
    while (i + lanes <= dst.len) : (i += lanes) dst[i..][0..lanes].* = overWords(format, load(dst, i), @bitCast(load(src, i)));
    for (dst[i..], src[i..]) |*d, px| d.* = over(format, d.*, .fromPixel(px));
}

const half_lanes = lanes / 2;

/// `ink` scaled by each of `n` coverage bytes, then `over` each pixel; 0 leaves one as it was.
/// `solid` is an ink whose alpha is 255: scaled, its alpha is the coverage itself.
inline fn maskStep(comptime n: comptime_int, comptime solid: bool, comptime format: Format, dst: *[n]u32, a: @Vector(n, u8), color: *const Premul) void {
    const ink = color.pixel();
    if (@as(@Int(.unsigned, n * 8), @bitCast(a)) == 0) return;
    const W = @Vector(n * 4, u16);
    const spread: W = @shuffle(u8, a, undefined, @as([n * 4]i32, byte_places[0 .. n * 4].*));
    const s = mul255Of(n * 4, @bitCast(@as(@Vector(n, u32), @splat(ink))), spread);
    const d: @Vector(n, u32) = dst.*;
    const alpha: W = if (solid) spread else @shuffle(u8, s, undefined, @as([n * 4]i32, alpha_places[0 .. n * 4].*));
    const blended: @Vector(n, u32) = @bitCast(s +| mul255Of(n * 4, @bitCast(d), @as(W, @splat(255)) - alpha));
    // Where nothing is covered, `blended` is `d` again; only XRGB's alpha byte would change.
    const made: @Vector(n, u32) = if (format == .argb8888) @splat(0) else @select(u32, a != @as(@Vector(n, u8), @splat(0)), @as(@Vector(n, u32), @splat(0xff000000)), @as(@Vector(n, u32), @splat(0)));
    dst.* = blended | made;
}

/// Products of 16-bit numbers, many at once. The processor has instructions for both, but from the plain
/// version the compiler makes 32-bit products as soon as the result is shifted: six times the work.
const Products = struct {
    /// How many numbers of 16 bits an instruction takes, 0 when it is left to the compiler.
    const wide = if (builtin.zig_backend != .stage2_llvm or builtin.cpu.arch != .x86_64) 0 else if (builtin.cpu.has(.x86, .avx2)) 16 else 8;
    const rounds = wide == 16 or (wide == 8 and builtin.cpu.has(.x86, .ssse3));

    extern fn @"llvm.x86.avx2.pmulh.w"(@Vector(16, i16), @Vector(16, i16)) @Vector(16, i16);
    extern fn @"llvm.x86.avx2.pmul.hr.sw"(@Vector(16, i16), @Vector(16, i16)) @Vector(16, i16);
    extern fn @"llvm.x86.sse2.pmulh.w"(@Vector(8, i16), @Vector(8, i16)) @Vector(8, i16);
    extern fn @"llvm.x86.ssse3.pmul.hr.sw.128"(@Vector(8, i16), @Vector(8, i16)) @Vector(8, i16);

    /// The upper half of each product.
    inline fn high(comptime n: comptime_int, a: @Vector(n, i16), b: @Vector(n, i16)) @Vector(n, i16) {
        if (wide == 0 or n < 8) return highPlain(n, a, b);
        if (n == 8) return @"llvm.x86.sse2.pmulh.w"(a, b);
        if (n == 16 and wide == 16) return @"llvm.x86.avx2.pmulh.w"(a, b);
        return join(n, high(n / 2, half(n, 0, a), half(n, 0, b)), high(n / 2, half(n, 1, a), half(n, 1, b)));
    }
    inline fn highPlain(comptime n: comptime_int, a: @Vector(n, i16), b: @Vector(n, i16)) @Vector(n, i16) {
        return @truncate((@as(@Vector(n, i32), a) *% @as(@Vector(n, i32), b)) >> @splat(16));
    }

    /// Each product over 32768, rounded, halves up.
    inline fn rounded(comptime n: comptime_int, a: @Vector(n, i16), b: @Vector(n, i16)) @Vector(n, i16) {
        if (!rounds or n < 8) return roundedPlain(n, a, b);
        if (n == 8) return @"llvm.x86.ssse3.pmul.hr.sw.128"(a, b);
        if (n == 16 and wide == 16) return @"llvm.x86.avx2.pmul.hr.sw"(a, b);
        return join(n, rounded(n / 2, half(n, 0, a), half(n, 0, b)), rounded(n / 2, half(n, 1, a), half(n, 1, b)));
    }
    inline fn roundedPlain(comptime n: comptime_int, a: @Vector(n, i16), b: @Vector(n, i16)) @Vector(n, i16) {
        const all = @as(@Vector(n, i32), a) *% @as(@Vector(n, i32), b);
        return @truncate((all +% @as(@Vector(n, i32), @splat(1 << 14))) >> @splat(15));
    }

    inline fn half(comptime n: comptime_int, comptime which: comptime_int, v: @Vector(n, i16)) @Vector(n / 2, i16) {
        return @shuffle(i16, v, undefined, Places(n).same[which * n / 2 ..][0 .. n / 2].*);
    }
    inline fn join(comptime n: comptime_int, a: @Vector(n / 2, i16), b: @Vector(n / 2, i16)) @Vector(n, i16) {
        return @shuffle(i16, a, b, Places(n).both);
    }
    fn Places(comptime n: comptime_int) type {
        return struct {
            const same: [n]i32 = blk: {
                var m: [n]i32 = undefined;
                for (&m, 0..) |*to, i| to.* = i;
                break :blk m;
            };
            const both: [n]i32 = blk: {
                var m = same;
                for (m[n / 2 ..], 0..) |*to, i| to.* = ~@as(i32, i);
                break :blk m;
            };
        };
    }
};

/// `ink` on `n` pixels through their coverage; 0 leaves one as it was, 255 gives the ink itself (over the
/// ground, when it is see-through). `solid` is an ink whose alpha is 255, `lifts` one that only bends where it is
/// the lighter of the two (`Ink.lifts`).
inline fn inkStep(comptime n: comptime_int, comptime solid: bool, comptime lifts: bool, comptime format: Format, dst: *[n]u32, a: @Vector(n, u8), ink: *const Ink) void {
    if (@as(@Int(.unsigned, n * 8), @bitCast(a)) == 0) return;
    const B = @Vector(n * 4, u8);
    const W = @Vector(n * 4, i16);
    const U = @Vector(n * 4, u16);
    const each = @as([lanes * 4]i32, channel_places)[0 .. n * 4].*;
    const both = @as([lanes * 8]i32, twice_places)[0 .. n * 8].*;
    const ground: B = @bitCast(@as(@Vector(n, u32), dst.*));
    const own: B = @bitCast(@as(@Vector(n, u32), @splat(ink.color.pixel())));
    // What the pixel is where the ink covers all of it.
    const full: B = if (solid) own else own +| mul255Of(n * 4, ground, @splat(255 - @as(u16, ink.color.a)));
    const d: W = ground;
    const far = @as(W, full) -% d;
    const up = @as(W, @shuffle(i16, @as(@Vector(4, i16), ink.up), undefined, each));
    const leant = if (lifts) @as(W, @max(far, @as(W, @splat(0)))) *% up else far *% @select(i16, far < @as(W, @splat(0)), @as(W, @shuffle(i16, @as(@Vector(4, i16), ink.down), undefined, each)), up);
    // The coverage in both bytes of a number: 257 times it.
    const twice: U = @bitCast(@as(@Vector(n * 8, u8), @shuffle(u8, a, undefined, both)));
    const cover: W = @bitCast(twice >> @splat(8));
    // The coverage, of 16384, and its bend: more where the ink is lighter, less where it is darker. No more than
    // 16256 times 16513 / 65536, so the sum stays between 0 and 16384, and at both ends there is none.
    var bend = Products.high(n * 4, cover *% (@as(W, @splat(255)) -% cover), leant);
    if (format == .argb8888) {
        // What shows through the ground isn't known, so only as much as the ground is there: at a window's own round
        // corner, not at all.
        const there: W = @shuffle(u8, ground, undefined, @as([n * 4]i32, alpha_places[0 .. n * 4].*));
        bend = Products.high(n * 4, bend << @splat(2), (there +% (there >> @splat(7))) << @splat(6));
    }
    const part = @as(W, @bitCast((twice >> @splat(2)) +% (twice >> @splat(15)))) +% bend;
    // That much of the way, rounded. It ends between the two, so nothing is cut off here.
    const sum = d +% Products.rounded(n * 4, far +% far, part);
    const mixed: B = @min(@max(sum, @as(W, @splat(0))), @as(W, @splat(255)));
    if (format == .argb8888) {
        // No colour above its alpha, whatever the bend and the rounding did.
        const most: B = @shuffle(u8, mixed, undefined, @as([n * 4]i32, alpha_places[0 .. n * 4].*));
        dst.* = @as(@Vector(n, u32), @bitCast(@min(mixed, most)));
        return;
    }
    const made = @select(u32, a != @as(@Vector(n, u8), @splat(0)), @as(@Vector(n, u32), @splat(0xff000000)), @as(@Vector(n, u32), @splat(0)));
    dst.* = @as(@Vector(n, u32), @bitCast(mixed)) | made;
}

/// `maskStep` or `inkStep`, by what the ink is.
inline fn drawStep(comptime n: comptime_int, comptime solid: bool, comptime lifts: bool, comptime format: Format, dst: *[n]u32, a: @Vector(n, u8), ink: anytype) void {
    if (@TypeOf(ink) == *const Ink) inkStep(n, solid, lifts, format, dst, a, ink) else maskStep(n, solid, format, dst, a, ink);
}

/// A row of coverage in `ink`.
pub fn inkRow(format: Format, dst: []u32, cov: []const u8, ink: *const Ink) void {
    std.debug.assert(dst.len == cov.len);
    if (ink.color.a == 0) return;
    switch (format) {
        inline else => |f| {
            var i: usize = 0;
            while (i + lanes <= dst.len) : (i += lanes) inkStep(lanes, false, false, f, dst[i..][0..lanes], cov[i..][0..lanes].*, ink);
            if (i == dst.len) return;
            if (dst.len == 1) return inkStep(1, false, false, f, dst[0..1], cov[0..1].*, ink);
            // The rest in one step too: the row's last pixels once more, those that are done with a coverage of 0.
            const Step = @Int(.unsigned, lanes * 8);
            const done: std.math.Log2Int(Step) = @intCast((i + lanes - dst.len) * 8);
            if (dst.len >= lanes) {
                const last: Step = @bitCast(cov[dst.len - lanes ..][0..lanes].*);
                inkStep(lanes, false, false, f, dst[dst.len - lanes ..][0..lanes], @bitCast(last >> done << done), ink);
                return;
            }
            var few: [lanes]u32 = @splat(0);
            var part: [lanes]u8 = @splat(0);
            for (dst, cov, few[0..dst.len], part[0..dst.len]) |d, v, *to, *a| {
                to.* = d;
                a.* = v;
            }
            inkStep(lanes, false, false, f, &few, part, ink);
            for (dst, few[0..dst.len]) |*d, v| d.* = v;
        },
    }
}

/// The rows of `Canvas.glyph`: `wide` pixels of each, of which the mask has `w`.
fn glyphRows(comptime format: Format, pixels: []u32, pitch: usize, rows: usize, cov: []const u8, stride: usize, w: usize, wide: usize, ink_in: anytype, comptime solid: bool, comptime lifts: bool) void {
    // A copy of its own, so that the compiler knows the pixels written can't change it.
    const kept = ink_in.*;
    const ink = &kept;
    // Everything the rows touch is checked here, once.
    std.debug.assert(rows > 0 and w > 0 and w <= stride and wide <= pitch);
    var to = pixels[0 .. (rows - 1) * pitch + wide].ptr;
    var from = cov[0 .. (rows - 1) * stride + w].ptr;
    const last = wide - wide % lanes - if (wide % lanes == 0) @as(usize, lanes) else 0;
    // The last step's coverage: only what belongs to this row.
    const Step = @Int(.unsigned, lanes * 8);
    const others: std.math.Log2Int(Step) = @intCast((lanes - (w - last)) * 8);
    const own = @as(Step, std.math.maxInt(Step)) >> others;
    // The rows where a whole step may be read there.
    const free = if (cov.len >= last + lanes) (cov.len - last - lanes) / stride + 1 else 0;
    for (0..rows) |y| {
        var i: usize = 0;
        while (i < last) : (i += lanes) drawStep(lanes, solid, lifts, format, to[i..][0..lanes], from[i..][0..lanes].*, ink);
        // Read back to front where the mask ends too soon, and at the start of a tiny one byte by byte.
        const bits: Step = if (y < free)
            @as(Step, @bitCast(from[last..][0..lanes].*)) & own
        else if (y * stride + w >= lanes)
            @as(Step, @bitCast((from + w - lanes)[0..lanes].*)) >> others
        else blk: {
            var few: [lanes]u8 = @splat(0);
            for (few[0 .. w - last], from[last..w]) |*f, v| f.* = v;
            break :blk @bitCast(few);
        };
        if (wide - last == lanes) {
            drawStep(lanes, solid, lifts, format, to[last..][0..lanes], @bitCast(bits), ink);
        } else {
            drawStep(half_lanes, solid, lifts, format, to[last..][0..half_lanes], @bitCast(@as(@Int(.unsigned, half_lanes * 8), @truncate(bits))), ink);
        }
        to += pitch;
        from += stride;
    }
}

/// `color` scaled by each coverage byte, then `over` each pixel of `dst`: a glyph's row. The same
/// bytes as `over(dst, color.scale(a))`, with 0 leaving a pixel as it was, alpha byte and all.
pub fn maskRow(format: Format, dst: []u32, cov: []const u8, color: Premul) void {
    std.debug.assert(dst.len == cov.len);
    var i: usize = 0;
    switch (format) {
        inline else => |f| while (i + lanes <= dst.len) : (i += lanes) maskStep(lanes, false, f, dst[i..][0..lanes], cov[i..][0..lanes].*, &color),
    }
    for (dst[i..], cov[i..]) |*d, a| {
        if (a != 0) d.* = over(format, d.*, if (a == 255) color else color.scale(a));
    }
}

/// `color` scaled by `byte(value)` for each pixel, then `over` it: a row of a shadow or a path. A
/// value that rounds to 0 leaves its pixel as it was (alpha byte and all), as a path always did.
fn coverRow(format: Format, dst: []u32, values: []const f32, color: Premul) void {
    std.debug.assert(dst.len == values.len);
    const ink: Bytes = @bitCast(@as(Words, @splat(color.pixel())));
    var i: usize = 0;
    while (i + lanes <= dst.len) : (i += lanes) {
        const b = bytesOf(values[i..][0..lanes].*);
        const on = b != @as(PerPixel, @splat(0));
        if (!@reduce(.Or, on)) continue;
        const s = mul255Bytes(ink, @as(Wide, @shuffle(u8, b, undefined, byte_to_pixel)));
        const d = load(dst, i);
        dst[i..][0..lanes].* = @select(u32, on, overWords(format, d, s), d);
    }
    for (dst[i..], values[i..]) |*d, v| {
        const b = color_mod.byte(v);
        if (b > 0) d.* = over(format, d.*, color.scale(b));
    }
}

/// What of a pixel at a box's edge the box covers, and how much of that lies within its border, both of 255.
const Share = packed struct(u16) {
    cover: u8,
    inner: u8,

    const whole: Share = .{ .cover = 255, .inner = 255 };

    /// `border` device pixels wide; without one, all of it is within.
    fn of(at: Near, border: f32) Share {
        const cover = at.cover(0);
        if (cover <= 0) return .{ .cover = 0, .inner = 0 };
        return .{ .cover = color_mod.byte(cover), .inner = if (border > 0) color_mod.byte(at.cover(border) / cover) else 255 };
    }

    /// `of` for `lanes` pixels.
    fn several(at: NearOf(Floats), border: f32) [lanes]Share {
        const cover = at.cover(0);
        const some = cover > @as(Floats, @splat(0));
        const inner: PerPixel = if (border > 0) bytesOf(at.cover(border) / cover) else @splat(255);
        const covers: @Vector(lanes, u16) = bytesOf(cover);
        const inners: @Vector(lanes, u16) = @select(u8, some, inner, @as(PerPixel, @splat(0)));
        return @bitCast(covers | inners << @splat(8));
    }

    /// What the box's part of the pixel is, not yet scaled by `cover`.
    ///
    /// The fill and the border cover parts of the pixel that don't overlap, so their shares add
    /// up. Blended one after the other, the second would also cover the first's share and let the
    /// background through (25% at an even split; zui review 2026-12-09).
    fn color(p: Share, fill: Premul, edge: Premul) Premul {
        if (p.inner == 255) return fill;
        if (p.inner == 0) return edge;
        return fill.scale(p.inner).plus(edge.scale(255 - p.inner));
    }
};

/// How far a slanted edge reaches over a pixel from its middle: half its diagonal, and a little for rounding.
const diagonal = 0.7072;

/// Where a pixel is against an edge: all it takes to know how much of it is inside.
///
/// Most toolkits have only the distance, and take half a pixel less it for the coverage. That is right for level and
/// upright edges. A slanted edge crosses more of a pixel, up to its diagonal, so it came out too hard, a staircase one
/// could see when zoomed in, and a corner's coverage up to 13 levels in 255 off, a hairline's 22. With the edge's
/// slant and bend it is within 1 to 3 (zui-stress/rendering-2026-12-24, 2026-12-24).
pub const Near = NearOf(f32);

/// `Near` for `T`, an f32 or a vector of them.
fn NearOf(comptime T: type) type {
    return struct {
        /// How far the pixel's middle is from the edge, negative inside.
        d: T,
        /// The edge's direction, as the longer and the shorter side of a slope of length 1.
        long: T = every(T, 1),
        short: T = every(T, 0),
        /// How much the edge turns in a pixel, away from what is outside: 1 / its radius there.
        bend: T = every(T, 0),

        /// How much of the pixel is inside, `inset` further in than the edge.
        pub fn cover(n: @This(), inset: f32) T {
            const d = n.d + every(T, inset);
            const straight = @max(every(T, 0), @min(every(T, 1), every(T, 0.5) - d));
            if (T == f32) {
                if (d >= diagonal) return 0;
                if (d <= -diagonal) return 1;
                if (n.short == 0 and n.bend == 0) return straight;
            }
            // Further in, a corner is rounder: its radius is shorter by as much.
            const bend = if (inset > 0) n.bend / @max(every(T, 1) - n.bend * every(T, inset), every(T, 0.2)) else n.bend;
            const area = areaWithin(T, d, n.long, n.short, @min(bend, every(T, 1)));
            if (T == f32) return area;
            const none = every(T, 0);
            const level = (n.short == none) & (n.bend == none);
            const near = pick(T, level, straight, area);
            return pick(T, d >= every(T, diagonal), none, pick(T, d <= every(T, -diagonal), every(T, 1), near));
        }
    };
}

/// The part of a pixel on the inner side of an edge `d` from its middle: exact for a straight one. A bent one falls
/// away from the straight on both sides of where it is nearest, by `bend` / 2 times the square of the way along, and
/// so leaves out `bend` / 24 times the cube of its length within the pixel. `T` is f32 or a vector of them.
inline fn areaWithin(comptime T: type, d: T, long: T, short: T, bend: T) T {
    const one = every(T, 1);
    const half = every(T, 0.5);
    const zero = every(T, 0);
    const s = @abs(d);
    // Up to `whole_`, the edge runs from one side of the pixel to the other; past it, it cuts off a corner.
    const whole_ = (long - short) * half;
    const left = @max((long + short) * half - s, zero);
    const per_long = one / long;
    const per_both = one / @max(long * short, every(T, 1e-6));
    const across = pick(T, s <= whole_, per_long, left * per_both);
    const beyond = pick(T, s <= whole_, half - s * per_long, left * left * per_both * half);
    const straight = pick(T, d > zero, beyond, one - beyond);
    return @max(zero, @min(one, straight - bend * across * across * across * every(T, 1.0 / 24.0)));
}

inline fn every(comptime T: type, v: f32) T {
    return if (T == f32) v else @splat(v);
}

inline fn pick(comptime T: type, which: anytype, a: T, b: T) T {
    return if (T == f32) (if (which) a else b) else @select(f32, which, a, b);
}

fn Which(comptime T: type) type {
    return if (T == f32) bool else @Vector(@typeInfo(T).vector.len, bool);
}
inline fn whichBoth(comptime T: type, a: Which(T), b: Which(T)) Which(T) {
    return if (T == f32) a and b else a & b;
}
inline fn whichNot(comptime T: type, a: Which(T)) Which(T) {
    return if (T == f32) !a else ~a;
}
inline fn whichAny(comptime T: type, a: Which(T)) bool {
    return if (T == f32) a else @reduce(.Or, a);
}

/// `e` as shapes use it: within `exponent_range`.
pub fn clampExponent(e: f32) f32 {
    if (!(e == e)) return g2_exponent;
    return std.math.clamp(e, exponent_range[0], exponent_range[1]);
}

/// `x^e` for `x >= 0`, by multiplying for the common exponents.
inline fn powE(comptime T: type, x: T, e: f32) T {
    if (e == 2) return x * x;
    if (e == 4) return (x * x) * (x * x);
    if (e == 5) return (x * x) * (x * x) * x;
    return pick(T, x > every(T, 0), power(T, x, e), every(T, 0));
}

/// `x^e` for `x > 0`: 2 to the power of `e` times the logarithm, each a short sum, many at once. Results are kept
/// within f32's normal numbers. `std.math.pow`, one at a time, was most of the time a corner of RyOS's curve (3.3)
/// took: a button that moves went from 16.3 to 5.2 µs (zui-stress/curves-2027-01-01).
inline fn power(comptime T: type, x: T, e: f32) T {
    const Bits = if (T == f32) i32 else @Vector(@typeInfo(T).vector.len, i32);
    const Shift = if (T == f32) u5 else @Vector(@typeInfo(T).vector.len, u5);
    const all = struct {
        inline fn all(v: i32) Bits {
            return if (T == f32) v else @splat(v);
        }
    }.all;
    const by: Shift = if (T == f32) 23 else @splat(23);
    // x is m * 2^k, with m from 0.707 to 1.414.
    const bits: Bits = @bitCast(x);
    const k = (bits -% all(0x3f3504f3)) >> by;
    const m: T = @bitCast(bits -% (k << by));
    const t = (m - every(T, 1)) / (m + every(T, 1));
    const t2 = t * t;
    const log = @as(T, @floatFromInt(k)) + every(T, 2.8853900817779268) * t * (every(T, 1) + t2 * (every(T, 1.0 / 3.0) + t2 * (every(T, 1.0 / 5.0) + t2 * (every(T, 1.0 / 7.0) + t2 * every(T, 1.0 / 9.0)))));
    const y = @min(@max(log * every(T, e), every(T, -126)), every(T, 127));
    // To the nearest whole number. `@round` calls a function for each lane on processors before SSE 4.1.
    const whole = @as(Bits, @intFromFloat(y + every(T, 128.5))) - all(128);
    const f = (y - @as(T, @floatFromInt(whole))) * every(T, 0.6931471805599453);
    const part = every(T, 1) + f * (every(T, 1) + f * (every(T, 1.0 / 2.0) + f * (every(T, 1.0 / 6.0) + f * (every(T, 1.0 / 24.0) + f * (every(T, 1.0 / 120.0) + f * every(T, 1.0 / 720.0))))));
    return part * @as(T, @bitCast((whole + all(127)) << by));
}

/// `x^(1/e)` for `x >= 0`.
inline fn rootE(comptime T: type, x: T, e: f32) T {
    if (e == 2) return @sqrt(x);
    if (e == 4) return @sqrt(@sqrt(x));
    if (e == 5) return fifthRoot(T, x);
    return pick(T, x > every(T, 0), power(T, x, 1 / e), every(T, 0));
}

/// Every corner has this curve but a circle's and a window's, and `pow` was most of the time they took. A first
/// guess from the bits of the number (3% off at most), then twice Halley's step, which leaves 1/500 of the last
/// place; what is left is f32's own rounding. Past 1e36, thousands of pixels away, it stays at that one's.
inline fn fifthRoot(comptime T: type, v: T) T {
    const x = @min(v, every(T, 1e36));
    const Bits = if (T == f32) i32 else @Vector(@typeInfo(T).vector.len, i32);
    const offset: Bits = if (T == f32) 851972573 else @splat(851972573);
    const bits: Bits = @bitCast(x);
    const guess: Bits = @intFromFloat(@as(T, @floatFromInt(bits)) * every(T, 0.2));
    var y: T = @bitCast(guess + offset);
    inline for (0..2) |_| {
        const y5 = (y * y) * (y * y) * y;
        y += y * ((x - y5) / @max(every(T, 3) * y5 + every(T, 2) * x, every(T, std.math.floatMin(f32))));
    }
    return y;
}

/// A box in device space: centre, half sizes, corner radius and exponent.
pub const Shape = struct {
    cx: f32,
    cy: f32,
    hw: f32,
    hh: f32,
    r: f32,
    e: f32,

    /// The shape of a device rectangle with corners `radius` device pixels (capped at half the
    /// shorter side) and exponent `exponent` (kept within `exponent_range`). The radius is kept in 64ths of a
    /// pixel: then where a pixel lies in a corner is exact, and the same corner of every box is the same.
    pub fn init(d: DeviceRect, radius: f32, exponent: f32) Shape {
        const hw = @as(f32, @floatFromInt(d.width())) / 2;
        const hh = @as(f32, @floatFromInt(d.height())) / 2;
        return .{
            .cx = @as(f32, @floatFromInt(d.x0)) + hw,
            .cy = @as(f32, @floatFromInt(d.y0)) + hh,
            .hw = hw,
            .hh = hh,
            .r = if (radius > 0) @round(@min(radius, @min(hw, hh)) * 64) / 64 else 0,
            .e = clampExponent(exponent),
        };
    }

    /// The shape of a box where it is, between pixels too (`Canvas.boxBetween`), with corners `radius` logical pixels.
    /// Kept in 256ths of a pixel, which nobody sees: then it looks the same to the bit whole pixels further on.
    pub fn between(rect: Rect, scale: Scale, radius: f32, exponent: f32) Shape {
        const s = scale.factor();
        const hw = fine(rect.w * s / 2);
        const hh = fine(rect.h * s / 2);
        const r = fine(scale.px(radius));
        return .{ .cx = fine((rect.x + rect.w / 2) * s), .cy = fine((rect.y + rect.h / 2) * s), .hw = hw, .hh = hh, .r = if (r > 0) @min(r, @min(hw, hh)) else 0, .e = clampExponent(exponent) };
    }

    fn fine(v: f32) f32 {
        return @round(v * 256) / 256;
    }

    /// Signed distance from (`px`, `py`) to the edge, negative inside. Exact on straight edges and
    /// for circular corners; for other exponents it is the corner's implicit function divided by its
    /// gradient, which is exact on the curve and a close estimate near it: what anti-aliasing needs.
    pub fn distance(s: *const Shape, px: f32, py: f32) f32 {
        return s.near(px, py, 0).d;
    }

    /// `distance`, with the slant and the bend of the edge there, for `Near.cover` up to `inset` further in.
    pub inline fn near(s: *const Shape, px: f32, py: f32, inset: f32) Near {
        const qx = @abs(px - s.cx) - (s.hw - s.r);
        const qy = @abs(py - s.cy) - (s.hh - s.r);
        if (qx <= 0 or qy <= 0 or s.r <= 0) return .{ .d = @max(qx, qy) - s.r };
        const at = s.around(f32, qx, qy);
        // Far from a corner with a high exponent, gx * gx passes f32's range and the slope came out
        // infinite: a distance of 0, half covered, many pixels away (a shadow's box at exponent
        // 20 showed through; found by a test, zui 2026-12-11). Only then, the long way round.
        const d = if (std.math.isInf(at.steep)) blk: {
            const g = std.math.hypot(at.gx, at.gy) * (at.n / at.sum);
            break :blk if (g > 1e-6) s.r * (at.n - 1) / g else s.r * (at.n - 1);
        } else at.d;
        if (d >= diagonal or d <= -diagonal - inset) return .{ .d = d };
        const turn = s.turned(f32, qx, qy, at);
        // Too far out or in for these sums, where they don't matter: all of the pixel is out, or in.
        if (!(turn.long > 0 and turn.short >= 0 and turn.bend >= 0)) return .{ .d = d };
        return .{ .d = d, .long = turn.long, .short = turn.short, .bend = turn.bend };
    }

    /// A corner's formula at a pixel.
    fn Around(comptime T: type) type {
        return struct {
            /// How far from the edge, as `near` says it.
            d: T,
            /// What the formula comes to (1 on the edge), and its root.
            sum: T,
            n: T,
            /// Its slope, a side at a time and in all.
            gx: T,
            gy: T,
            steep: T,
        };
    }

    /// The sums of `near` in a corner, `qx` and `qy` out from its centre. `T` is an f32 or a vector of them.
    inline fn around(s: *const Shape, comptime T: type, qx: T, qy: T) Around(T) {
        if (s.e == 2) {
            const from = @sqrt(qx * qx + qy * qy);
            return .{ .d = from - every(T, s.r), .sum = undefined, .n = undefined, .gx = qx, .gy = qy, .steep = from };
        }
        const mx = qx / every(T, s.r);
        const my = qy / every(T, s.r);
        const ax = powE(T, mx, s.e);
        const ay = powE(T, my, s.e);
        const sum = ax + ay;
        const n = rootE(T, sum, s.e);
        // |grad| of the e-norm: |(mx^(e-1), my^(e-1))| / n^(e-1), and n^(e-1) = sum / n.
        const gx = ax / mx;
        const gy = ay / my;
        const steep = @sqrt(gx * gx + gy * gy);
        const g = steep * n / sum;
        const out = every(T, s.r) * (n - every(T, 1));
        return .{ .d = pick(T, g > every(T, 1e-6), out / g, out), .sum = sum, .n = n, .gx = gx, .gy = gy, .steep = steep };
    }

    /// Which way the edge goes by a pixel, and how it bends: `Near`'s.
    inline fn turned(s: *const Shape, comptime T: type, qx: T, qy: T, at: Around(T)) struct { long: T, short: T, bend: T } {
        const per = every(T, 1) / at.steep;
        const r = every(T, s.r);
        return .{
            .long = @max(at.gx, at.gy) * per,
            .short = @min(at.gx, at.gy) * per,
            // How a curve that is where a formula is 1 bends, from the formula's first and second slopes.
            .bend = if (s.e == 2)
                every(T, 1) / r
            else
                every(T, (s.e - 1) / s.r) * (at.gx / (qx / r) * at.gy * at.gy + at.gy / (qy / r) * at.gx * at.gx) * (per * per * per),
        };
    }

    /// What of each of the pixels from column `x` on the box covers, on the row whose centre is at `py`:
    /// `Share.of(near(…))`, to the bit.
    fn shares(s: *const Shape, x: i32, py: f32, border: f32, out: []Share) void {
        var i: usize = 0;
        while (i < out.len) : (i += lanes) {
            const step = s.sharesStep(x + @as(i32, @intCast(i)), py, border);
            const n = @min(lanes, out.len - i);
            if (n == lanes) out[i..][0..lanes].* = step else @memcpy(out[i..], step[0..n]);
        }
    }

    fn sharesStep(s: *const Shape, x: i32, py: f32, border: f32) [lanes]Share {
        return Share.several(s.nearRow(middles(x), py, border), border);
    }

    /// The middles of the pixels from column `x` on.
    inline fn middles(x: i32) Floats {
        return @as(Floats, @floatFromInt(@as(@Vector(lanes, i32), @splat(x)) + std.simd.iota(i32, lanes))) + every(Floats, 0.5);
    }

    /// How much of each of the pixels from column `x` on is inside, on the row whose centre is at `py`.
    fn coverStep(s: *const Shape, x: usize, py: f32) [lanes]f32 {
        return s.nearRow(middles(@intCast(x)), py, 0).cover(0);
    }

    /// `near` for `lanes` pixels of a row.
    fn nearRow(s: *const Shape, px: Floats, py: f32, inset: f32) NearOf(Floats) {
        const row_qy = @abs(py - s.cy) - (s.hh - s.r);
        const rounded = s.r > 0 and row_qy > 0;
        const qx = @abs(px - every(Floats, s.cx)) - every(Floats, s.hw - s.r);
        const qy = every(Floats, row_qy);
        const straight = @max(qx, qy) - every(Floats, s.r);
        const zero = every(Floats, 0);
        const in_corner = qx > zero;
        if (!rounded or !@reduce(.Or, in_corner)) return .{ .d = straight };
        // Outside the corner any place in it does: it isn't looked at.
        const cx = pick(Floats, in_corner, qx, every(Floats, s.r));
        const at = s.around(Floats, cx, qy);
        // So far out that the formula leaves f32's range.
        if (!@reduce(.And, at.steep < every(Floats, 1e18))) return s.nearEach(px, py, inset);
        const turn = s.turned(Floats, cx, qy, at);
        const good = in_corner & (turn.long > zero) & (turn.short >= zero) & (turn.bend >= zero);
        return .{
            .d = pick(Floats, in_corner, at.d, straight),
            .long = pick(Floats, good, turn.long, every(Floats, 1)),
            .short = pick(Floats, good, turn.short, zero),
            .bend = pick(Floats, good, turn.bend, zero),
        };
    }

    /// `nearRow`, a pixel at a time.
    fn nearEach(s: *const Shape, px: Floats, py: f32, inset: f32) NearOf(Floats) {
        var d: [lanes]f32 = undefined;
        var long: [lanes]f32 = undefined;
        var short: [lanes]f32 = undefined;
        var bend: [lanes]f32 = undefined;
        for (@as([lanes]f32, px), 0..) |one, i| {
            const at = s.near(one, py, inset);
            d[i] = at.d;
            long[i] = at.long;
            short[i] = at.short;
            bend[i] = at.bend;
        }
        return .{ .d = d, .long = long, .short = short, .bend = bend };
    }

    /// The columns at least `depth` in from both sides, within `area`; none are [`area.x1`, `area.x1`).
    fn columnsBetween(s: *const Shape, depth: f32, area: DeviceRect) [2]i32 {
        const reach = s.hw - depth;
        const first: f32 = @floatFromInt(area.x0);
        const last: f32 = @floatFromInt(area.x1);
        if (!(reach > 0)) return .{ area.x1, area.x1 };
        const from = std.math.clamp(@ceil(s.cx - reach - 0.5), first, last);
        const to = std.math.clamp(@floor(s.cx + reach - 0.5) + 1, from, last);
        return if (from < to) .{ @intFromFloat(from), @intFromFloat(to) } else .{ area.x1, area.x1 };
    }

    /// The pixels of the row whose centre is at `py` that lie whole inside the edge drawn `inset` device
    /// pixels further in, as [start, end) within [`x0`, `x_end`); empty (both `x_end`) on rows that
    /// touch it at the top or bottom. Every pixel in it has a `Near.cover(inset)` of 1, so callers
    /// can skip working it out there (tested pixel by pixel).
    pub fn solidSpan(s: *const Shape, py: f32, inset: f32, x0: usize, x_end: usize) [2]usize {
        const none: [2]usize = .{ x_end, x_end };
        // Half a pixel in from a straight side is whole.
        const depth = inset + 0.5;
        const first: f32 = @floatFromInt(x0);
        const last: f32 = @floatFromInt(x_end);
        // Rows clear of the top and bottom edges and of the corners: the straight middle.
        if (@abs(py - s.cy) - s.hh <= -@max(s.r, depth)) {
            const reach = s.hw - depth;
            if (!(reach > 0)) return none;
            const lo = std.math.clamp(@ceil(s.cx - reach - 0.5), first, last);
            const hi = std.math.clamp(@floor(s.cx + reach - 0.5) + 1, lo, last);
            return .{ @intFromFloat(lo), @intFromFloat(hi) };
        }
        // Rows through the corners. A circle is nothing but corners: before 2026-12-14 every
        // pixel of one worked out its own distance (a calculator's 35 round keys took 6 of its
        // 7.5 ms). The run inside the corner curve drawn `depth` further in is solid. Its ends
        // are estimated from that curve, then checked with `distance` itself, a little deeper
        // than needed (`cornerDepth`); a failed end gives up pixels rather than take one that fails.
        //
        // Why two checked ends hold for every pixel between them: along a row, `distance` is
        // flat between the corners and, in each corner, has no bump above -r/2. It may dip
        // below the flat value first (high exponents), then grows to the edge. So above -r/2,
        // "at least `depth` in" is one run, as long as `depth` is at most r/2 and the flat
        // middle passes too. Below -r/2 the corner estimate does have bumps: up to 0.09 r for
        // exponents under 2, and its f32 underflow deep inside corners of exponent 20. All
        // checked against the f64 formula and this f32 code (zui-stress/tally-2026-12-14-a/
        // probes, 2026-12-14): bumps above -r/2 and f32 errors stayed under 4e-7 r, which
        // `cornerDepth` covers many times over.
        const deep = inset + s.cornerDepth();
        const qy = @abs(py - s.cy) - (s.hh - s.r);
        const left_in = s.r - deep;
        if (!(deep <= s.r / 2 and qy > 0 and qy < left_in)) return none;
        const v = qy / left_in;
        const u = if (s.e == 2) @sqrt(@max(1 - v * v, 0)) else rootE(f32, @max(1 - powE(f32, v, s.e), 0), s.e);
        const reach = s.hw - s.r + left_in * u;
        var lo: usize = @intFromFloat(std.math.clamp(@ceil(s.cx - reach - 0.5), first, last));
        var hi: usize = @intFromFloat(std.math.clamp(@floor(s.cx + reach - 0.5) + 1, @as(f32, @floatFromInt(lo)), last));
        // The curve there is exact for circles and within a pixel or two otherwise: step in
        // from a failed end in growing strides, then out again while the next pixel passes.
        var stride: usize = 1;
        while (lo < hi and !s.inside(lo, py, deep)) : (stride *= 2) lo = @min(lo + stride, hi);
        stride = 1;
        while (hi > lo and !s.inside(hi - 1, py, deep)) : (stride *= 2) hi = hi - @min(stride, hi - lo);
        if (!(hi > lo)) return none;
        for (0..2) |_| {
            if (lo > x0 and s.inside(lo - 1, py, deep)) lo -= 1;
            if (hi < x_end and s.inside(hi, py, deep)) hi += 1;
        }
        return .{ lo, hi };
    }

    /// The columns of a row: outside `from` and `to` it is clear, and `whole` of them are whole.
    const Runs = struct { from: i32, to: i32, whole: [2]i32 };

    /// A row through the corners of a shape between pixels, as far as it is in `area`. Its `whole` is empty where there
    /// is none, or where finding it takes longer than it saves (small corners, measured 2027-01-01).
    fn runs(s: *const Shape, py: f32, inset: f32, area: DeviceRect) Runs {
        var out: Runs = .{ .from = area.x0, .to = area.x1, .whole = .{ area.x1, area.x1 } };
        const qy = @abs(py - s.cy) - (s.hh - s.r);
        if (s.r <= @as(f32, if (s.e == 2) 10 else 20)) return out;
        if (s.e != 2) {
            const lo, const hi = s.solidSpan(py, inset, @intCast(area.x0), @intCast(area.x1));
            out.whole = .{ @intCast(lo), @intCast(hi) };
            return out;
        }
        if (!(qy > 0)) return out;
        // A circle says it itself. `cornerDepth`'s margin is far more than these sums are off.
        const first: f32 = @floatFromInt(area.x0);
        const last: f32 = @floatFromInt(area.x1);
        const outer = s.r + s.cornerDepth();
        const wide = s.hw - s.r + @sqrt(@max(outer * outer - qy * qy, 0));
        const from = std.math.clamp(@floor(s.cx - wide - 0.5), first, last);
        out.from = @intFromFloat(from);
        out.to = @intFromFloat(std.math.clamp(@ceil(s.cx + wide - 0.5) + 1, from, last));
        const inner = s.r - inset - s.cornerDepth();
        if (!(inner > qy)) return out;
        const reach = s.hw - s.r + @sqrt(inner * inner - qy * qy);
        const lo = std.math.clamp(@ceil(s.cx - reach - 0.5), first, last);
        const hi = std.math.clamp(@floor(s.cx + reach - 0.5) + 1, lo, last);
        if (lo < hi) out.whole = .{ @intFromFloat(lo), @intFromFloat(hi) };
        return out;
    }

    /// How far in from a corner's curve a pixel is surely whole: half its diagonal, and the margin `solidSpan` needs.
    fn cornerDepth(s: *const Shape) f32 {
        return diagonal + (1 + s.r) / 65536;
    }

    /// Whether the pixels `deep` inside, on a row that is `qy` into the corners, are one run (`solidSpan`).
    fn solidRow(s: *const Shape, qy: f32, deep: f32) bool {
        return deep <= s.r / 2 and qy < s.r - deep;
    }

    /// Whether pixel column `x` on the row at `py` is at least `depth` inside, as `distance` says.
    fn inside(s: *const Shape, x: usize, py: f32, depth: f32) bool {
        return s.distance(@as(f32, @floatFromInt(x)) + 0.5, py) <= -depth;
    }

    /// The pixels of the row whose centre is at `py` that the shape may cover, as [start, end)
    /// within [`x0`, `x_end`): every pixel outside it has a `Near.cover` of 0 (tested pixel by
    /// pixel). Only a circle's corner rows are cut down; on other rows it is all of [`x0`, `x_end`).
    pub fn coverSpan(s: *const Shape, py: f32, x0: usize, x_end: usize) [2]usize {
        const qy = @abs(py - s.cy) - (s.hh - s.r);
        if (s.e != 2 or !(qy > 0) or x_end <= x0) return .{ x0, x_end };
        // Before 2026-12-14 a round key also worked out the distance of every pixel in the fifth
        // of its square outside the circle: most of the distances a calculator's 35 round keys
        // worked out. On these rows `distance` is sqrt(qx² + qy²) - r, or qy - r between the
        // corners, which is never more. Each step rounds monotonically, so it never falls as a
        // pixel moves away from the centre: past one uncovered pixel, every pixel further out on
        // that side is uncovered too.
        const outer = s.r + diagonal;
        const reach = s.hw - s.r + @sqrt(@max(outer * outer - qy * qy, 0));
        const first: f32 = @floatFromInt(x0);
        const last: f32 = @floatFromInt(x_end);
        // The estimates sit left and right of the centre, so the uncovered pixel found next to
        // each end lies on its own side.
        var lo: usize = @intFromFloat(std.math.clamp(@ceil(s.cx - reach - 0.5), first, last));
        var hi: usize = @intFromFloat(std.math.clamp(@floor(s.cx + reach - 0.5) + 1, first, last));
        while (lo > x0 and s.covers(lo - 1, py)) lo -= 1;
        while (hi < x_end and s.covers(hi, py)) hi += 1;
        // Then in past any uncovered pixels, each checked.
        while (lo < hi and !s.covers(lo, py)) lo += 1;
        while (hi > lo and !s.covers(hi - 1, py)) hi -= 1;
        return .{ lo, hi };
    }

    /// Whether pixel column `x` on the row at `py` may have any coverage, as `distance` says.
    fn covers(s: *const Shape, x: usize, py: f32) bool {
        return s.distance(@as(f32, @floatFromInt(x)) + 0.5, py) < diagonal;
    }

    /// On a row past the straight sides (into the top or bottom corner band, or beyond the box),
    /// the pixels between the corners, as [start, end) within [`x0`, `x_end`): for each of them
    /// `distance` takes its straight branch and returns the same `qy - r`. Empty (both `x_end`)
    /// elsewhere. The ends are checked with the very test `distance` makes; that test holds on
    /// one run of pixels around the centre (float rounding is monotonic), so the run between two
    /// checked ends is all in (tested pixel by pixel against `distance`).
    pub fn flatSpan(s: *const Shape, py: f32, x0: usize, x_end: usize) [2]usize {
        const none: [2]usize = .{ x_end, x_end };
        const qy = @abs(py - s.cy) - (s.hh - s.r);
        if (!(qy > 0) or x_end <= x0) return none;
        const reach = s.hw - s.r;
        if (!(reach >= 0)) return none;
        const first: f32 = @floatFromInt(x0);
        const last: f32 = @floatFromInt(x_end);
        var lo: usize = @intFromFloat(std.math.clamp(@ceil(s.cx - reach - 0.5), first, last));
        var hi: usize = @intFromFloat(std.math.clamp(@floor(s.cx + reach - 0.5) + 1, first, last));
        // The estimate is within a pixel of the true ends; a few checked steps settle it.
        for (0..3) |_| {
            if (lo > x0 and s.straightAt(lo - 1)) lo -= 1;
            if (lo < hi and !s.straightAt(lo)) lo += 1;
            if (hi < x_end and s.straightAt(hi)) hi += 1;
            if (hi > lo and !s.straightAt(hi - 1)) hi -= 1;
        }
        if (!(hi > lo and s.straightAt(lo) and s.straightAt(hi - 1))) return none;
        return .{ lo, hi };
    }

    /// `distance`'s test for "between the corners" at pixel column `x`.
    fn straightAt(s: *const Shape, x: usize) bool {
        const px = @as(f32, @floatFromInt(x)) + 0.5;
        return @abs(px - s.cx) - (s.hw - s.r) <= 0;
    }

    /// Half the box's width at height `y` from its centre: where the edge is on that row. 0 outside.
    fn halfWidthAt(s: *const Shape, y: f32) f32 {
        const ay = @abs(y);
        if (ay >= s.hh) return 0;
        const into = ay - (s.hh - s.r);
        if (into <= 0 or s.r <= 0) return s.hw;
        const v = into / s.r;
        const u = if (s.e == 2) @sqrt(@max(1 - v * v, 0)) else rootE(f32, @max(1 - powE(f32, v, s.e), 0), s.e);
        return s.hw - s.r + s.r * u;
    }
};

/// A box blurred by a Gaussian: the value at a point is the Gaussian-weighted share of the box
/// around it. Across each row the box is an interval, so that part is exact (the error function);
/// down the rows it is summed in a few steps. The idea is Evan Wallace's ("Fast rounded rectangle
/// shadows", 2020), here with superellipse corners.
const Blurred = struct {
    cx: f32,
    cy: f32,
    hw: f32,
    hh: f32,
    r: f32,
    e: f32,
    /// 0 for a hard shadow.
    sigma: f32,
    /// How much the edge of its box hides, in thirds. Only the pixels at that edge depend on it, and thirds are near
    /// enough there: a box that fades in needs four masks, not one a frame.
    solid: u2 = 0,

    const steps = 6;

    fn of(cast: Cast, owner: Shape, solid: u2) Blurred {
        const s = cast.shape(owner);
        return .{ .cx = s.cx, .cy = s.cy, .hw = s.hw, .hh = s.hh, .r = s.r, .e = s.e, .sigma = cast.sigma, .solid = solid };
    }

    /// What `valueIn` needs that depends only on the row, worked out once per row.
    const Row = struct {
        kind: enum { none, sharp, straight, stepped },
        /// sqrt(1/2) / sigma.
        k: f32 = 0,
        /// Straight rows: erf(hi * k) - erf(lo * k), the Gaussian's share down the column.
        span: f32 = 0,
        /// Stepped rows: the box's half width at each step's row, and how much of the Gaussian that step has. Steps next to
        /// each other of the same width, as all are between the corners, count as one.
        half: [steps]f32 = undefined,
        weight: [steps]f32 = undefined,
        count: usize = 0,
        /// Stepped rows: within `inner_reach` of the centre (across) every step's share across is
        /// exactly 1 (`erf` is ±1 from 4 on, and this keeps a margin), so the value there is
        /// `inner`, summed as `valueIn` sums it. A negative reach: no such pixels.
        inner_reach: f32 = -1,
        inner: f32 = 0,
    };

    fn row(b: *const Blurred, py: f32) Row {
        if (b.sigma == 0) return .{ .kind = .sharp };
        const y = py - b.cy;
        const k = std.math.sqrt1_2 / b.sigma;
        // The Gaussian's offsets t (from the pixel, down) whose rows y - t are inside the box.
        const lo = @max(-3 * b.sigma, y - b.hh);
        const hi = @min(3 * b.sigma, y + b.hh);
        if (hi <= lo) return .{ .kind = .none };
        // All those rows straight (clear of the corners): exact in both directions.
        const straight = b.hh - b.r;
        if (y - hi >= -straight and y - lo <= straight) {
            return .{ .kind = .straight, .k = k, .span = erf(f32, hi * k) - erf(f32, lo * k) };
        }
        const shape: Shape = .{ .cx = b.cx, .cy = b.cy, .hw = b.hw, .hh = b.hh, .r = b.r, .e = b.e };
        var r: Row = .{ .kind = .stepped, .k = k };
        const step = (hi - lo) / steps;
        var t = lo + step / 2;
        var narrowest = b.hw;
        for (0..steps) |_| {
            const half = shape.halfWidthAt(y - t);
            if (r.count == 0 or r.half[r.count - 1] != half) {
                r.half[r.count] = half;
                r.weight[r.count] = 0;
                r.count += 1;
            }
            r.weight[r.count - 1] += gaussian(t, b.sigma) * step;
            narrowest = @min(narrowest, half);
            t += step;
        }
        // Where (x ± half) * k is at least 4.01 for every step's half, with a pixel to spare.
        r.inner_reach = narrowest - 4.01 / k - 1;
        for (r.weight[0..r.count]) |weight| r.inner += weight;
        return r;
    }

    /// The shadow's value at (`px`, `py`) on row `r`. `T` is an f32 or `Floats`.
    inline fn valueIn(b: *const Blurred, comptime T: type, r: *const Row, px: T, py: f32) T {
        const x = px - every(T, b.cx);
        switch (r.kind) {
            .none => return every(T, 0),
            .sharp => {
                const shape: Shape = .{ .cx = b.cx, .cy = b.cy, .hw = b.hw, .hh = b.hh, .r = b.r, .e = b.e };
                return (if (T == f32) shape.near(px, py, 0) else shape.nearRow(px, py, 0)).cover(0);
            },
            .straight => return across(T, x, b.hw, r.k) * every(T, 0.5 * r.span),
            .stepped => {
                var total = every(T, 0);
                for (r.half[0..r.count], r.weight[0..r.count]) |half, weight| total += across(T, x, half, r.k) * every(T, weight);
                return total;
            },
        }
    }

    /// The shadow beside its box on the row at `py`, from column `x` on. It goes only on the part of a pixel that `owner`
    /// leaves free. But the box is then painted over all of the pixel, as much as it covers of it, and hides some of the
    /// shadow too: there has to be more of it by that. So a pixel of which a solid box covers a part has all of the
    /// shadow, one of a clear box only the free part's, and in the end either looks as if both had been cut exactly.
    /// (Until 2026-12-24 it was the free part's always, a bright seam around solid boxes; and one that moved had a
    /// pixel of shadow showing through it all around.)
    ///
    /// `lanes` pixels at a time. One at a time, with `erf` from a table, was three quarters of a frame in which a box
    /// with a shadow moved or grew (2026-12-24).
    fn beside(b: *const Blurred, owner: *const Shape, r: *const Row, x: usize, py: f32, out: []f32) void {
        const clear_row = @abs(py - owner.cy) >= owner.hh + 1;
        var i: usize = 0;
        while (i < out.len) : (i += lanes) {
            const columns = @as(@Vector(lanes, i32), @splat(@intCast(x + i))) + std.simd.iota(i32, lanes);
            const px = @as(Floats, @floatFromInt(columns)) + every(Floats, 0.5);
            // Away from the corners every step of a stepped row has the whole Gaussian: the same value all along.
            const inner = r.kind == .stepped and @reduce(.And, @abs(px - every(Floats, b.cx)) <= every(Floats, r.inner_reach));
            var values = if (inner) every(Floats, r.inner) else b.valueIn(Floats, r, px, py);
            if (!clear_row) {
                // A pixel a whole pixel clear of the box's rectangle has none of the box over it, whatever the corners.
                const off_box = @abs(px - every(Floats, owner.cx)) >= every(Floats, owner.hw + 1);
                if (!@reduce(.And, off_box)) {
                    const covered = pick(Floats, off_box, every(Floats, 0), owner.nearRow(px, py, 0).cover(0));
                    // A hard shadow's edge and the box's run side by side, mostly: what both cover is under the box.
                    const free = if (r.kind == .sharp) @max(values - covered, every(Floats, 0)) else values * (every(Floats, 1) - covered);
                    const hides = every(Floats, @as(f32, @floatFromInt(b.solid)) / 3);
                    values = free / @max(every(Floats, 1) - covered * hides, every(Floats, 1e-6));
                }
            }
            const n = @min(lanes, out.len - i);
            if (n == lanes) out[i..][0..lanes].* = values else @memcpy(out[i..], @as([lanes]f32, values)[0..n]);
        }
    }

    fn value(b: *const Blurred, px: f32, py: f32) f32 {
        const r = b.row(py);
        return b.valueIn(f32, &r, px, py);
    }

    /// The share of a Gaussian across `x` that lies within `-half .. half`.
    inline fn across(comptime T: type, x: T, half: f32, k: f32) T {
        if (half <= 0) return every(T, 0);
        const per = every(T, k);
        return every(T, 0.5) * (erf(T, (x + every(T, half)) * per) - erf(T, (x - every(T, half)) * per));
    }

    fn gaussian(x: f32, sigma: f32) f32 {
        return @exp(-(x * x) / (2 * sigma * sigma)) / (std.math.sqrt2 * @sqrt(std.math.pi) * sigma);
    }
};

/// The corners of boxes, worked out once. A box lies on whole pixels, so its four corners are mirrored copies of one,
/// and every box with the same radius, curve and border has the same.
const Corners = struct {
    /// How many are kept, 2 KB each at most. The one used longest ago makes room for a new one.
    const kept = 16;
    /// The largest radius, in device pixels.
    const side = 32;

    const Key = packed struct(u64) {
        /// In 64ths of a pixel, as `Shape.init` has it.
        radius: u16,
        border: u16,
        /// The bits of an f32: never 0, so no key is.
        exponent: u32,
    };

    const Row = struct {
        /// The first pixel with any cover, and where the pixels at the edge end: after them it is all fill
        /// (`solid`), or the row is as it is between the corners.
        first: u8,
        end: u8,
        solid: bool,
        parts: [side]Share,
    };

    const Corner = struct {
        rows: [side]Row,
        /// How many rows and columns there are.
        n: u32,

        /// A pixel `cx` from the box's side and `cy` from its top or bottom; null outside the corner.
        fn at(k: *const Corner, cx: i32, cy: i32) ?Share {
            if (cx >= k.n or cy >= k.n) return null;
            const row = &k.rows[@intCast(cy)];
            if (cx < row.first) return .{ .cover = 0, .inner = 0 };
            return if (cx < row.end) row.parts[@intCast(cx)] else .{ .cover = 255, .inner = 255 };
        }
    };

    keys: [kept]u64 = @splat(0),
    used: [kept]u32 = @splat(0),
    uses: u32 = 0,
    corners: [kept]Corner = undefined,

    /// What this box's corners are known by. Null for one that isn't kept: too big, too far out for its pixels'
    /// places to be exact, or square.
    fn keyOf(s: Shape, outer: DeviceRect, border: f32) ?Key {
        const far = 1 << 20;
        if (!(s.r >= 1 and s.r <= side) or @trunc(border) != border or border > 1024 or
            @max(outer.width(), outer.height()) > 1 << 17 or
            @min(outer.x0, outer.y0) < -far or @max(outer.x1, outer.y1) > far) return null;
        return .{ .radius = @intFromFloat(s.r * 64), .border = @intFromFloat(border), .exponent = @bitCast(s.e) };
    }

    fn find(cache: *const Corners, key: Key) ?usize {
        const same = @as(@Vector(kept, u64), cache.keys) == @as(@Vector(kept, u64), @splat(@bitCast(key)));
        return if (std.simd.firstTrue(same)) |i| i else null;
    }

    fn get(cache: *Corners, key: Key, split: ?Canvas.Split) ?*const Corner {
        const strip = split orelse return cache.of(key);
        if (cache.find(key)) |i| return &cache.corners[i];
        strip.corners.add(key);
        return null;
    }

    fn of(cache: *Corners, key: Key) *const Corner {
        cache.uses +%= 1;
        const i = cache.find(key) orelse blk: {
            var oldest: usize = 0;
            for (cache.used, 0..) |u, i| if (cache.uses -% u > cache.uses -% cache.used[oldest]) {
                oldest = i;
            };
            cache.keys[oldest] = @bitCast(key);
            build(&cache.corners[oldest], key);
            break :blk oldest;
        };
        cache.used[i] = cache.uses;
        return &cache.corners[i];
    }

    fn build(corner: *Corner, key: Key) void {
        const r = @as(f32, @floatFromInt(key.radius)) / 64;
        const border: f32 = @floatFromInt(key.border);
        const s: Shape = .{ .hw = r, .hh = r, .cx = r, .cy = r, .r = r, .e = @bitCast(key.exponent) };
        const deep = border + s.cornerDepth();
        corner.n = @intFromFloat(@ceil(r - 0.5));
        for (corner.rows[0..corner.n], 0..) |*row, y| {
            const py = @as(f32, @floatFromInt(y)) + 0.5;
            const solid_ok = s.solidRow(r - py, deep);
            row.first = @intCast(corner.n);
            row.end = @intCast(corner.n);
            row.solid = false;
            const parts = row.parts[0..corner.n];
            s.shares(0, py, border, parts);
            while (row.first > 0 and parts[row.first - 1].cover > 0) row.first -= 1;
            // What is whole at the end is one with the fill between the corners.
            if (solid_ok) {
                row.solid = true;
                while (row.end > row.first and parts[row.end - 1] == Share.whole) row.end -= 1;
            }
        }
    }
};

/// The coverage of a blurred box, independent of its colour and background.
/// In the straight middle the same column (or row) repeats, so a large panel
/// needs only the four corners and one sample along each straight edge.
/// Boxes that differ only in how long that middle is have the same mask: a window
/// that is resized keeps its own, and cards of many sizes share one.
const ShadowTiles = struct {
    const Key = struct {
        owner: Shape,
        blur: Blurred,
        w: u32,
        h: u32,

        /// So many sigmas in from its edge a shadow is as dark as in its middle, to an eighth of a step of 255. (Until 2027 it was 5.7, where
        /// not even an f32 differs. A menu with a soft shadow is narrower than that, and had a mask of its own for every width while it grew.)
        const even = 3.3;

        fn across(key: *const Key) Axis {
            const o = key.owner;
            const b = key.blur;
            return .init(key.w, o.cx, o.hw - @max(o.r, 1), b.cx, b.hw - b.r - even * b.sigma);
        }

        fn down(key: *const Key) Axis {
            const o = key.owner;
            const b = key.blur;
            // The whole six-sigma interval lies on the straight sides.
            return .init(key.h, o.cy, o.hh - @max(o.r, 1), b.cy, b.hh - b.r - 3 * b.sigma);
        }
    };
    /// A box as its mask has it, and how many columns and rows were taken out of its straight middle for that.
    const Short = struct { key: Key, columns: u32, rows: u32 };
    const Tile = struct {
        key: ?Key = null,
        /// When it was last drawn, counted in draws. The one longest ago makes room for a new one.
        used: u64 = 0,
        x: Axis = undefined,
        y: Axis = undefined,
    };
    const few = 24;
    const small = 128 * 1024;
    const large = 512 * 1024;
    /// What each holds is in `masks`, or for the last ones in `wide`: a panel's at 150 to 200%, whose soft part is that
    /// much bigger. Only what is drawn into costs memory: about 8 KB for a card's shadow.
    tiles: [few + 2]Tile = @splat(.{}),
    masks: [few][small]u8 = undefined,
    wide: [2][large]u8 = undefined,
    draws: u64 = 0,

    const Axis = struct {
        first: usize,
        last: usize,
        stride: usize,

        fn init(n: usize, a: f32, inner_a: f32, b: f32, inner_b: f32) Axis {
            // Stay two pixels clear of the limits so rounding of the
            // distance and Gaussian calculations cannot change a sample.
            const start = @max(a - inner_a, b - inner_b) + 2;
            const end = @min(a + inner_a, b + inner_b) - 2;
            const limit: f32 = @floatFromInt(n);
            const left: usize = @intFromFloat(std.math.clamp(@ceil(start), 0, limit));
            const right: usize = @intFromFloat(std.math.clamp(@floor(end), 0, limit));
            if (left >= right) return .{ .first = n, .last = n, .stride = n };
            return .{ .first = left, .last = right, .stride = n - (right - left) + 1 };
        }

        fn source(axis: Axis, i: usize) usize {
            if (i < axis.first) return i;
            if (i < axis.last) return axis.first;
            return axis.first + 1 + (i - axis.last);
        }

        fn centre(axis: Axis, i: usize) f32 {
            const pos = if (i <= axis.first) i else axis.last + (i - axis.first - 1);
            return @as(f32, @floatFromInt(pos)) + 0.5;
        }

        /// How much of the middle a mask can do without: all but a few pixels, so that there still is one after rounding.
        fn spare(axis: Axis) u32 {
            return @intCast(axis.last - axis.first -| 4);
        }

        /// The axis of the same box with `n` more in its middle.
        fn longer(axis: Axis, n: u32) Axis {
            return .{ .first = axis.first, .last = axis.last + n, .stride = axis.stride };
        }
    };

    fn keyOf(bounds: DeviceRect, owner: Shape, blur: Blurred) ?Short {
        if (blur.sigma == 0 or bounds.width() > 16384 or bounds.height() > 16384 or
            bounds.x1 > 1 << 22 or bounds.y1 > 1 << 22) return null;
        var key: Key = .{ .owner = owner, .blur = blur, .w = bounds.width(), .h = bounds.height() };
        // Only normalise a centre if translating it by whole pixels loses
        // no precision. A fractional shift changes the coverage.
        if (!relative(&key.owner.cx, bounds.x0) or !relative(&key.owner.cy, bounds.y0) or
            !relative(&key.blur.cx, bounds.x0) or !relative(&key.blur.cy, bounds.y0)) return null;
        const columns = key.across().spare();
        const rows = key.down().spare();
        // Halves, taken from what is larger: nothing is rounded.
        const half_w = @as(f32, @floatFromInt(columns)) / 2;
        const half_h = @as(f32, @floatFromInt(rows)) / 2;
        inline for (.{ &key.owner, &key.blur }) |shape| {
            shape.cx -= half_w;
            shape.hw -= half_w;
            shape.cy -= half_h;
            shape.hh -= half_h;
        }
        key.w -= columns;
        key.h -= rows;
        return .{ .key = key, .columns = columns, .rows = rows };
    }

    fn paint(cache: *ShadowTiles, c: *Canvas, bounds: DeviceRect, area: DeviceRect, short: *const Short, p: Premul) bool {
        // Reuse the mask on partial redraws too, but don't build one for a small clip.
        const seen = if (c.split) |strip| strip.clip.meet(bounds).meet(c.whole()) else area;
        const tile = cache.get(short.key, seen.area() * 2 >= bounds.area(), c.split) orelse return false;
        const mask = cache.maskOf(tile);
        const xs = tile.x.longer(short.columns);
        const ys = tile.y.longer(short.rows);
        const left: usize = @intCast(area.x0 - bounds.x0);
        const right: usize = @intCast(area.x1 - bounds.x0);
        const mid0 = std.math.clamp(xs.first, left, right);
        const mid1 = std.math.clamp(xs.last, mid0, right);
        for (@intCast(area.y0)..@intCast(area.y1)) |y| {
            const row = ys.source(@intCast(@as(i32, @intCast(y)) - bounds.y0));
            const cov = mask[row * xs.stride ..][0..xs.stride];
            const dst = c.row(y)[@intCast(area.x0)..@intCast(area.x1)];
            if (left < mid0) maskRow(c.format, dst[0 .. mid0 - left], cov[left..mid0], p);
            if (mid0 < mid1 and cov[xs.first] > 0) overSpan(c.format, dst[mid0 - left .. mid1 - left], p.scale(cov[xs.first]));
            if (mid1 < right) maskRow(c.format, dst[mid1 - left ..], cov[xs.source(mid1)..][0 .. right - mid1], p);
        }
        return true;
    }

    fn maskOf(cache: *ShadowTiles, tile: *const Tile) []u8 {
        const i = tile - &cache.tiles[0];
        return if (i < few) &cache.masks[i] else &cache.wide[i - few];
    }

    fn relative(v: *f32, origin: i32) bool {
        const exact = @as(f64, v.*) - @as(f64, @floatFromInt(origin));
        v.* = @floatCast(exact);
        return @abs(v.*) <= 32768 and @as(f64, v.*) == exact;
    }

    fn find(cache: *ShadowTiles, key: Key) ?*Tile {
        for (&cache.tiles) |*tile| if (tile.key) |*k| {
            if (k.w == key.w and k.h == key.h and std.meta.eql(k.*, key)) return tile;
        };
        return null;
    }

    fn get(cache: *ShadowTiles, key: Key, build: bool, split: ?Canvas.Split) ?*const Tile {
        if (split == null) cache.draws += 1;
        if (cache.find(key)) |tile| {
            // Strips on other threads may say the same of it now.
            @atomicStore(u64, &tile.used, cache.draws, .monotonic);
            return tile;
        }
        if (!build) return null;
        const o = key.owner;
        const b = key.blur;
        const xs = key.across();
        const ys = key.down();
        const need = xs.stride * ys.stride;
        if (need > large) return null;
        const room = if (need > small) cache.tiles[few..] else cache.tiles[0..few];
        if (split) |strip| {
            strip.missed.store(true, .monotonic);
            return null;
        }
        var tile = &room[0];
        for (room[1..]) |*t| if (t.used < tile.used) {
            tile = t;
        };
        tile.used = cache.draws;
        tile.x = xs;
        tile.y = ys;
        tile.key = key;
        for (0..ys.stride) |row| {
            const py = ys.centre(row);
            const shade = b.row(py);
            // Its columns are the shadow's own up to the middle, and those after the middle.
            const line = cache.maskOf(tile)[row * xs.stride ..][0..xs.stride];
            const before = @min(xs.first + 1, xs.stride);
            fill(&o, &b, &shade, 0, py, line[0..before]);
            fill(&o, &b, &shade, xs.last, py, line[before..]);
        }
        return tile;
    }

    fn fill(owner: *const Shape, blur: *const Blurred, shade: *const Blurred.Row, x: usize, py: f32, out: []u8) void {
        var done: usize = 0;
        while (done < out.len) {
            var values: [256]f32 = undefined;
            const n = @min(values.len, out.len - done);
            blur.beside(owner, shade, x + done, py, values[0..n]);
            _ = coverBytes(out[done..][0..n], values[0..n]);
            done += n;
        }
    }
};

/// The error function, for an f32 or a vector of them, by multiplying and one division (Abramowitz and Stegun 7.1.28):
/// within 2e-6, a thousandth of what 8-bit colour can show, and exactly ±1 from 4 on.
inline fn erf(comptime T: type, x: T) T {
    const a = @min(@abs(x), every(T, 4));
    var s = every(T, 0.0000430638);
    inline for (.{ 0.0002765672, 0.0001520143, 0.0092705272, 0.0422820123, 0.0705230784, 1 }) |k| s = s * a + every(T, k);
    inline for (0..4) |_| s *= s;
    const v = every(T, 1) - every(T, 1) / s;
    return pick(T, x < every(T, 0), -v, v);
}

/// A gradient's colours along its line, and the pattern each pixel is rounded with. Every pixel's
/// colour follows from its place alone, so a partial redraw gives what a whole one gives.
const Ramp = struct {
    /// Pixels per step, on every processor: the pattern's width.
    const step = 8;
    const F = @Vector(step, f32);
    const W = @Vector(step, u32);

    /// Between two stops a channel (0 to 255) is `from + slope * k`.
    const Part = struct { end: f32, from: [4]f32, slope: [4]f32 };

    cx: f32,
    cy: f32,
    dx: f32,
    dy: f32,
    len: f32,
    /// Before the first stop, between each two, and after the last.
    parts: [max_stops + 1]Part,
    n: usize,

    /// What is added before rounding down, by a pixel's place: the 8 × 8 Bayer order, 1/128 to
    /// 127/128, so a colour that is a whole number stays as it is.
    const pattern: [8][step]f32 = blk: {
        var out: [8][step]f32 = undefined;
        for (0..8) |y| for (0..step) |x| {
            var r: usize = 0;
            for (0..3) |i| {
                r |= (((x ^ y) >> i) & 1) << (5 - 2 * i);
                r |= ((y >> i) & 1) << (4 - 2 * i);
            }
            out[y][x] = (@as(f32, @floatFromInt(r)) + 0.5) / 64.0;
        };
        break :blk out;
    };

    fn init(outer: DeviceRect, g: Gradient) Ramp {
        const angle = g.angle * std.math.pi / 180.0;
        const w: f32 = @floatFromInt(outer.width());
        const h: f32 = @floatFromInt(outer.height());
        const stops = g.stops[0..@min(g.stop_count, max_stops)];
        var r: Ramp = .{
            .cx = @as(f32, @floatFromInt(outer.x0)) + w / 2,
            .cy = @as(f32, @floatFromInt(outer.y0)) + h / 2,
            .dx = @sin(angle),
            .dy = -@cos(angle),
            .len = undefined,
            .parts = undefined,
            .n = stops.len + 1,
        };
        // A sine that is only rounding noise would make each row of a straight gradient slant.
        if (@abs(r.dx) < 1e-6) r.dx = 0;
        r.len = @max(@abs(w * r.dx) + @abs(h * r.dy), 1e-3);
        r.parts[0] = .{ .end = stops[0].at, .from = premulF(stops[0].color), .slope = @splat(0) };
        for (stops[0 .. stops.len - 1], stops[1..], r.parts[1..stops.len]) |a, b, *p| {
            const from = premulF(a.color);
            const to = premulF(b.color);
            const span = b.at - a.at;
            p.end = b.at;
            for (&p.from, &p.slope, from, to) |*f, *slope, u, v| {
                slope.* = if (span > 0) (v - u) / span else 0;
                f.* = if (span > 0) u - a.at * slope.* else v;
            }
        }
        r.parts[stops.len] = .{ .end = std.math.inf(f32), .from = premulF(stops[stops.len - 1].color), .slope = @splat(0) };
        for (r.parts[0..r.n]) |*p| for (&p.from, &p.slope) |*f, *slope| {
            f.* *= 255;
            slope.* *= 255;
        };
        return r;
    }

    /// Along a row the place on the line is `start + per * (x + 0.5)`.
    const Row = struct {
        start: f32,
        per: f32,
        bias: *const [step]f32,

        fn at(row_: Row, x: usize) f32 {
            return row_.start + row_.per * (@as(f32, @floatFromInt(x)) + 0.5);
        }
    };

    fn row(r: *const Ramp, y: usize) Row {
        const py = @as(f32, @floatFromInt(y)) + 0.5;
        return .{
            .start = ((py - r.cy) * r.dy - r.cx * r.dx) / r.len + 0.5,
            .per = r.dx / r.len,
            .bias = &pattern[y % 8],
        };
    }

    /// Which part `k` falls in; NaN in the last.
    fn partOf(r: *const Ramp, k: f32) usize {
        return for (r.parts[0 .. r.n - 1], 0..) |*p, i| {
            if (k <= p.end) break i;
        } else r.n - 1;
    }

    /// One pixel, worked out as `steps` works out each of its own.
    fn colour(r: *const Ramp, row_: Row, x: usize) Premul {
        const p = &r.parts[r.partOf(row_.at(x))];
        const px = @as(f32, @floatFromInt(x)) + 0.5;
        var ch: [4]u8 = undefined;
        for (&ch, p.from, p.slope) |*out, from, slope| {
            const v = (from + slope * row_.start + row_.bias[x % step]) + (slope * row_.per) * px;
            out.* = @intFromFloat(@max(0, @min(255, v)));
        }
        return .{ .r = ch[0], .g = ch[1], .b = ch[2], .a = ch[3] };
    }

    /// How many whole steps from `x` surely stay in `part`: up to a pixel short of its end, for
    /// rounding. Never past `end`.
    fn stepsLeft(r: *const Ramp, row_: Row, x: usize, part: usize, end: usize) usize {
        const room: f32 = @floatFromInt(end - x);
        const far = if (row_.per > 0)
            (r.parts[part].end - row_.at(x)) / row_.per - 1
        else if (row_.per < 0) blk: {
            // Stops may be out of order: the first of the earlier parts it falls back into.
            var bound = -std.math.inf(f32);
            for (r.parts[0..part]) |*p| bound = @max(bound, p.end);
            break :blk (bound - row_.at(x)) / row_.per - 1;
        } else room;
        return @as(usize, @intFromFloat(std.math.clamp(@floor(far), 0, room))) / step;
    }

    /// Whole steps inside one part, over what `dst` holds.
    fn steps(r: *const Ramp, format: Format, dst: []u32, row_: Row, x0: usize, part: usize) void {
        // Every value is kept between 0 and 255 before it becomes a byte.
        @setRuntimeSafety(false);
        const p = &r.parts[part];
        var base: [4]F = undefined;
        var slope: [4]F = undefined;
        for (&base, &slope, p.from, p.slope) |*b, *s, from, along| {
            b.* = @as(F, @splat(from + along * row_.start)) + @as(F, row_.bias.*);
            s.* = @splat(along * row_.per);
        }
        const solid = p.from[3] >= 255 and p.slope[3] == 0;
        // Along a row of one colour (a straight gradient, or before and after its stops) every
        // step is the same.
        const same = row_.per == 0 or std.mem.eql(f32, &p.slope, &.{ 0, 0, 0, 0 });
        if (same) {
            const word = words(&base, &slope, x0);
            if (@reduce(.And, word >> @splat(24) == @as(W, @splat(0)))) return;
            if (solid) return repeat(dst, word);
            var x: usize = 0;
            while (x < dst.len) : (x += step) overStep(format, dst[x..][0..step], word);
            return;
        }
        var x: usize = 0;
        while (x < dst.len) : (x += step) {
            const word = words(&base, &slope, x0 + x);
            if (solid) dst[x..][0..step].* = word else overStep(format, dst[x..][0..step], word);
        }
    }

    inline fn words(base: *const [4]F, slope: *const [4]F, x: usize) W {
        @setRuntimeSafety(false);
        const zero: F = @splat(0);
        const most: F = @splat(255);
        const px = @as(F, @splat(@floatFromInt(x))) + comptime @as(F, std.simd.iota(f32, step)) + @as(F, @splat(0.5));
        var word: W = @splat(0);
        inline for (.{ 16, 8, 0, 24 }, base, slope) |shift, b, s| {
            const v: @Vector(step, i32) = @intFromFloat(@max(zero, @min(most, b + s * px)));
            word |= @as(W, @bitCast(v)) << @splat(shift);
        }
        return word;
    }

    /// One step over what is there; a pixel whose colour came out clear stays as it is.
    inline fn overStep(format: Format, dst: *[step]u32, s: W) void {
        const d: W = dst.*;
        const out = overAny(step, format, d, @bitCast(s));
        dst.* = @select(u32, s >> @splat(24) == @as(W, @splat(0)), d, out);
    }

    fn repeat(dst: []u32, word: W) void {
        var x: usize = 0;
        while (x + 4 * step <= dst.len) : (x += 4 * step) {
            const chunk = dst[x..][0 .. 4 * step];
            inline for (0..4) |j| chunk[j * step ..][0..step].* = word;
        }
        while (x < dst.len) : (x += step) dst[x..][0..step].* = word;
    }
};

fn premulF(c: Color) [4]f32 {
    // As `Color.premultiplied`: NaN gives 0, so a gradient stop can't turn opaque or exceed alpha.
    const a = color_mod.unit(c.a);
    return .{ color_mod.unit(c.r) * a, color_mod.unit(c.g) * a, color_mod.unit(c.b) * a, a };
}

fn bilinear(px: []const u32, stride: usize, w: u32, h: u32, fx: f32, fy: f32) Premul {
    const x0: usize = @intFromFloat(fx);
    const y0: usize = @intFromFloat(fy);
    const x1 = @min(x0 + 1, w - 1);
    const y1 = @min(y0 + 1, h - 1);
    const wx = fx - @as(f32, @floatFromInt(x0));
    const wy = fy - @as(f32, @floatFromInt(y0));
    return .fromPixel(blend4(px[y0 * stride + x0], px[y0 * stride + x1], px[y1 * stride + x0], px[y1 * stride + x1], wx, wy));
}

/// Four pixels (two above, two below) mixed: `wx` towards the right ones, `wy` towards the lower.
fn blend4(a: u32, b: u32, cc: u32, d: u32, wx: f32, wy: f32) u32 {
    var out: u32 = 0;
    inline for (.{ 24, 16, 8, 0 }) |shift| {
        const ch = struct {
            fn ch(p: u32) f32 {
                return @floatFromInt((p >> shift) & 0xff);
            }
        }.ch;
        const top = ch(a) * (1 - wx) + ch(b) * wx;
        const bottom = ch(cc) * (1 - wx) + ch(d) * wx;
        out |= @as(u32, @intFromFloat(@round(std.math.clamp(top * (1 - wy) + bottom * wy, 0, 255)))) << shift;
    }
    return out;
}

const Mapping = struct {
    sx: f32,
    sy: f32,
    ox: f32,
    oy: f32,

    /// Where the lines of a sharp path go.
    x: Grid = .{},
    y: Grid = .{},

    fn apply(m: *const Mapping, p: [2]f32) [2]f32 {
        return .{ m.x.move(m.ox + p[0] * m.sx), m.y.move(m.oy + p[1] * m.sy) };
    }

    /// The same with its straight lines on whole pixels: `width` device pixels thick, or the edges of a fill
    /// when 0. `closed` as in `PathStyle`, and true for a fill.
    fn sharpened(from: Mapping, points: []const [2]f32, ends: []const u32, closed: bool, width: f32, sharp: f32) Mapping {
        var m = from;
        // First all of it, so that a symbol looks the same wherever it is.
        m.ox += (@floor(m.ox + 0.5) - m.ox) * sharp;
        m.oy += (@floor(m.oy + 0.5) - m.oy) * sharp;
        var x: Grid = .{};
        var y: Grid = .{};
        var start: usize = 0;
        for (ends) |end_raw| {
            const end = @min(end_raw, points.len);
            if (end <= start) continue;
            const drawn = points[start..end];
            start = end;
            // A line that comes back to where it began has no end there: a circle's first point is as outermost as its others.
            const back = drawn[drawn.len - 1];
            const ring = drawn.len > 3 and @abs(drawn[0][0] - back[0]) < 1e-3 and @abs(drawn[0][1] - back[1]) < 1e-3;
            const contour = if (ring) drawn[0 .. drawn.len - 1] else drawn;
            const last = if ((closed or ring) and contour.len > 2) contour.len else contour.len - 1;
            for (0..last) |i| {
                const a = m.apply(contour[i]);
                const b = m.apply(contour[(i + 1) % contour.len]);
                const dx = @abs(a[0] - b[0]);
                const dy = @abs(a[1] - b[1]);
                if (dx < Grid.straight and dy >= Grid.long) x.add((a[0] + b[0]) / 2);
                if (dy < Grid.straight and dx >= Grid.long) y.add((a[1] + b[1]) / 2);
                // A curve's outermost point is as a line there, if it is flat enough.
                if (i > 0 or last == contour.len) {
                    const p = m.apply(contour[(i + contour.len - 1) % contour.len]);
                    inline for (.{ &x, &y }, 0..) |g, k| if ((a[k] - p[k]) * (b[k] - a[k]) <= 0 and flatTop(&m, contour, i, k)) g.add(a[k]);
                }
            }
        }
        x.settle(width, sharp);
        y.settle(width, sharp);
        m.x = x;
        m.y = y;
        return m;
    }
};

/// Whether a contour runs along its point `i`, the outermost one in the direction `k`, for `Grid.long` pixels
/// without going more than `Grid.bent` away.
fn flatTop(m: *const Mapping, contour: []const [2]f32, i: usize, k: usize) bool {
    const top = m.apply(contour[i]);
    var far: [2]f32 = @splat(0);
    // Both ways, no further than a curve's few points: a straight line has been seen already.
    for (&far, [_]usize{ 1, contour.len - 1 }) |*f, by| {
        var at = i;
        var fallen: f32 = 0;
        for (0..@min(contour.len - 1, 16)) |_| {
            at = (at + by) % contour.len;
            const p = m.apply(contour[at]);
            const gone = @abs(p[1 - k] - top[1 - k]);
            const fall = @abs(p[k] - top[k]);
            if (!(gone >= f.*)) break;
            if (!(fall <= Grid.bent)) {
                const more = gone - f.*;
                // As far as it goes on this line. One that hardly turns is a piece of a curve, which leaves its top
                // more slowly than the line does: a circle of 24 pieces is as flat there as a round one.
                f.* = if (fall - fallen < Grid.piece * more) @max(f.*, gone * @sqrt(Grid.bent / fall)) else f.* + more * @max(Grid.bent - fallen, 0) / (fall - fallen);
                break;
            }
            f.* = gone;
            fallen = fall;
        }
    }
    return far[0] > 0 and far[1] > 0 and far[0] + far[1] >= Grid.long;
}

/// A stroke's width in whole pixels.
fn wholeWidth(width: f32) f32 {
    return @max(@floor(width + 0.5), 1);
}

/// Where a sharp path's straight lines are along one axis, and where they go. All else goes as far as the lines
/// it is between. In device pixels.
const Grid = struct {
    from: [most]f32 = undefined,
    to: [most]f32 = undefined,
    n: usize = 0,

    /// Symbols have fewer; further ones move along with their neighbours.
    const most = 16;
    /// How far off its axis a line may be, and how long it has to be.
    const straight = 0.02;
    const long = 1.5;
    /// A curve's flat piece at its very top is a line too, if it bends no more than this: a circle's outermost
    /// pixels are as clear as a square's.
    const bent = 0.08;
    /// How steep a line may leave a top as a piece of a curve: a circle of 16 pieces does so at 0.2.
    const piece = 0.25;
    /// The furthest anything moves, the whole symbol's own move and a stroke's added width included.
    const most_moved = 2;

    fn add(g: *Grid, at: f32) void {
        // Not NaN either.
        if (!(@abs(at) < 1 << 20)) return;
        var i: usize = 0;
        while (i < g.n and g.from[i] < at) i += 1;
        if (i < g.n and g.from[i] - at < 0.25) return;
        if (i > 0 and at - g.from[i - 1] < 0.25) return;
        if (g.n == most) return;
        std.mem.copyBackwards(f32, g.from[i + 1 .. g.n + 1], g.from[i..g.n]);
        g.from[i] = at;
        g.n += 1;
    }

    fn settle(g: *Grid, width: f32, sharp: f32) void {
        const whole = if (width > 0) wholeWidth(width) else 0;
        // An odd number of pixels has its middle in the middle of one.
        const middle: f32 = if (@mod(whole, 2) == 1) 0.5 else 0;
        var before: f32 = undefined;
        for (g.from[0..g.n], g.to[0..g.n], 0..) |at, *to, i| {
            var put = @floor(at - middle + 0.5) + middle;
            if (i > 0) {
                // Two lines with a gap between them keep one.
                const gap = at - g.from[i - 1];
                const least = if (gap >= width + 0.5) whole + 1 else 1;
                if (put - before < least and before + least - at <= 1) put = before + least;
                put = @max(put, before);
            }
            before = put;
            to.* = at + (put - at) * sharp;
        }
    }

    fn move(g: *const Grid, v: f32) f32 {
        if (g.n == 0) return v;
        if (!(v > g.from[0])) return v + (g.to[0] - g.from[0]);
        const last = g.n - 1;
        if (v >= g.from[last]) return v + (g.to[last] - g.from[last]);
        var i: usize = 1;
        while (v >= g.from[i]) i += 1;
        const share = (v - g.from[i - 1]) / (g.from[i] - g.from[i - 1]);
        return g.to[i - 1] + share * (g.to[i] - g.to[i - 1]);
    }
};

/// View-box points to device pixels, relative to `origin`'s top-left.
fn mapping(c: *const Canvas, rect: Rect, view: [2]f32, origin: DeviceRect) Mapping {
    const s = c.scale.factor();
    return .{
        .sx = rect.w * s / view[0],
        .sy = rect.h * s / view[1],
        .ox = rect.x * s - @as(f32, @floatFromInt(origin.x0)),
        .oy = rect.y * s - @as(f32, @floatFromInt(origin.y0)),
    };
}

/// The most segments `stroke` keeps on the stack; longer paths take the scratch.
const max_stroke_segments = 128;

/// Where a pixel is against the line of a stroke: how far its middle is from the nearest point of it, and on which side.
/// `T` is f32 or a vector of them.
fn FromLine(comptime T: type) type {
    return struct {
        /// The distance, squared.
        square: T,
        /// The longer side of the way there, squared.
        long: T,
        /// How much the edge turns in a pixel there (`Near.bend`).
        bend: T,

        const far: @This() = .{ .square = every(T, 1e12), .long = every(T, 1e12), .bend = every(T, 0) };

        /// How much of the pixel a line covers that is `half` thick on either side. A hairline is as light as it is thin.
        inline fn cover(l: @This(), half: f32) T {
            const d = @sqrt(l.square);
            const per = every(T, 1) / d;
            const long = @sqrt(l.long) * per;
            const short = @sqrt(@max(l.square - l.long, every(T, 0))) * per;
            const near_side = areaWithin(T, d - every(T, half), long, short, l.bend);
            if (half >= diagonal) return near_side;
            // So thin that the pixel can reach over its other edge.
            return @max(near_side - areaWithin(T, d + every(T, half), long, short, every(T, 0)), every(T, 0));
        }
    };
}

/// The way from where a pixel is to the nearest point of a line.
fn WayTo(comptime T: type) type {
    return struct {
        x: T,
        y: T,
        /// How much the edge turns in a pixel there (`Near.bend`).
        bend: T,

        const far: @This() = .{ .x = every(T, std.math.inf(f32)), .y = every(T, std.math.inf(f32)), .bend = every(T, 0) };

        inline fn square(w: @This()) T {
            return w.x * w.x + w.y * w.y;
        }
        inline fn which(mask_: anytype, a: @This(), b: @This()) @This() {
            return .{ .x = pick(T, mask_, a.x, b.x), .y = pick(T, mask_, a.y, b.y), .bend = pick(T, mask_, a.bend, b.bend) };
        }
        inline fn cover(w: @This(), half: f32) T {
            const l: FromLine(T) = .{ .square = w.square(), .long = @max(w.x * w.x, w.y * w.y), .bend = w.bend };
            return l.cover(half);
        }
    };
}

/// The nearest point of a stroke to each pixel, and the nearest of any other run.
///
/// Where two runs meet, at a corner or a crossing, a pixel can have an edge of both, and the nearer line alone says too
/// little: two lines that each cover half of it, one across the other, cover three quarters together (2026-12-24).
fn Meeting(comptime T: type) type {
    return struct {
        first: WayTo(T) = .far,
        run: T = every(T, -1),
        other: WayTo(T) = .far,

        inline fn take(m: *@This(), s: *const StrokeSegment, px: T, py: f32) void {
            var it = s.way(T, px, py);
            // On the line, where the way there has no direction to go by: across it.
            const here = it.square() < every(T, StrokeSegment.on);
            const across = @sqrt(s.per_len2 * StrokeSegment.on);
            it.x = pick(T, here, every(T, if (s.per_len2 > 0) -s.dy * across else 1e-3), it.x);
            it.y = pick(T, here, every(T, s.dx * across), it.y);
            const square = it.square();
            const run = every(T, s.run);
            const nearer = square < m.first.square();
            const same = run == m.run;
            const second = pick(T, nearer, m.first.square(), square) < m.other.square();
            // The nearest of this run stays what it is, or makes way for a nearer one of the same.
            m.other = .which(whichBoth(T, second, whichNot(T, same)), .which(nearer, m.first, it), m.other);
            m.first = .which(nearer, it, m.first);
            m.run = pick(T, nearer, run, m.run);
        }

        /// How much of the pixel they cover together.
        inline fn cover(m: @This(), half: f32) T {
            const a = m.first.cover(half);
            const square = m.other.square();
            const beyond = every(T, (half + diagonal) * (half + diagonal));
            const meets = whichBoth(T, square < beyond, a < every(T, 1));
            if (!whichAny(T, meets)) return a;
            const b = m.other.cover(half);
            // How much of it both cover depends on how their edges lie: the same way all of the lesser one, across each
            // other the one's share of the other, opposite ways nothing until the pixel is full.
            const along = (m.first.x * m.other.x + m.first.y * m.other.y) / @sqrt(m.first.square() * square);
            const crossed = a + b - a * b;
            const to = pick(T, along >= every(T, 0), @max(a, b), @min(a + b, every(T, 1)));
            return pick(T, meets, crossed + (to - crossed) * @abs(along), a);
        }
    };
}

/// One segment of a stroke in device pixels, and its bounding box.
const StrokeSegment = struct {
    a: [2]f32,
    dx: f32,
    dy: f32,
    /// 1 / its length squared, or 0 for a dot.
    per_len2: f32,
    /// The longer side of its slope, squared, for a length of 1: that of the way across it too.
    long: f32,
    /// How much the edge turns in a pixel at either end (`Near.bend`): round the end of a line, round a corner of
    /// it, and hardly at all where a curve goes on.
    bend: [2]f32,
    /// Which run it belongs to: a line without a corner in it. See `Meeting`.
    run: f32 = 0,
    x0: f32,
    x1: f32,
    y0: f32,
    y1: f32,

    /// The least turn from a segment to the next that is a corner, 45 degrees: a run ends there.
    const corner = 0.765;
    /// Nearer than this, squared, a pixel's middle is on the line, and the way there has no direction to go by.
    const on = 1e-6;

    fn of(a: [2]f32, b: [2]f32, bend: [2]f32) StrokeSegment {
        const dx = b[0] - a[0];
        const dy = b[1] - a[1];
        const len2 = dx * dx + dy * dy;
        return .{
            .a = a,
            .dx = dx,
            .dy = dy,
            .per_len2 = if (len2 > 0) 1 / len2 else 0,
            .long = if (len2 > 0) @max(dx * dx, dy * dy) / len2 else 1,
            .bend = bend,
            .x0 = @min(a[0], b[0]),
            .x1 = @max(a[0], b[0]),
            .y0 = @min(a[1], b[1]),
            .y1 = @max(a[1], b[1]),
        };
    }

    inline fn from(s: *const StrokeSegment, comptime T: type, px: T, py: f32) FromLine(T) {
        const it = s.way(T, px, py);
        const xx = it.x * it.x;
        const yy = it.y * it.y;
        const square = xx + yy;
        const here = square < every(T, on);
        return .{
            .square = pick(T, here, every(T, on), square),
            .long = pick(T, here, every(T, on * s.long), @max(xx, yy)),
            .bend = it.bend,
        };
    }

    /// The way from a pixel's middle to the nearest point of it.
    inline fn way(s: *const StrokeSegment, comptime T: type, px: T, py: f32) WayTo(T) {
        const zero = every(T, 0);
        const one = every(T, 1);
        const t = @max(zero, @min(((px - every(T, s.a[0])) * every(T, s.dx) + every(T, (py - s.a[1]) * s.dy)) * every(T, s.per_len2), one));
        return .{
            .x = every(T, s.a[0]) + every(T, s.dx) * t - px,
            .y = every(T, s.a[1]) + every(T, s.dy) * t - every(T, py),
            .bend = pick(T, t <= zero, every(T, s.bend[0]), pick(T, t >= one, every(T, s.bend[1]), zero)),
        };
    }
};

/// The segments of a stroke's lines, one after the other, in device pixels.
const StrokeWalk = struct {
    m: Mapping,
    points: []const [2]f32,
    ends: []const u32,
    closed: bool,
    half: f32,

    contour: []const [2]f32 = &.{},
    start: usize = 0,
    /// The contour's segments, those left out included.
    count: usize = 0,
    /// The one to come, and its direction. `count`: none.
    i: usize = 0,
    way: [2]f32 = undefined,
    /// The first one, which a closed line goes on to at its end.
    first: [2]f32 = undefined,
    /// How far the line turns into the one to come.
    turn: f32 = 0,
    /// The run of the one before. See `StrokeSegment.run`.
    run: f32 = -1,
    /// The contour's first segment has been given.
    begun: bool = false,

    /// A line that ends turns right round.
    const round = 2;

    fn next(w: *StrokeWalk) ?StrokeSegment {
        while (w.i >= w.count) {
            if (w.ends.len == 0) return null;
            const end = @min(w.ends[0], w.points.len);
            w.ends = w.ends[1..];
            if (end <= w.start) continue;
            w.contour = w.points[w.start..end];
            w.start = end;
            w.count = w.contour.len - 1 + @intFromBool(w.loops());
            w.i = 0;
            w.way = w.skip() orelse {
                // One point, or the same one again and again: a dot.
                w.i = w.count;
                const p = w.at(0);
                var dot: StrokeSegment = .of(p, p, .{ w.bend(round), w.bend(round) });
                w.run += 1;
                dot.run = w.run;
                return dot;
            };
            w.run += 1;
            w.begun = false;
            w.first = w.way;
            w.turn = if (w.loops()) between(w.last(), w.way) else round;
        }
        const a = w.at(w.i);
        const b = w.at(w.i + 1);
        const way = w.way;
        const before = w.turn;
        w.i += 1;
        const after: ?[2]f32 = w.skip() orelse if (w.loops()) w.first else null;
        w.turn = if (after) |then| between(way, then) else round;
        if (after) |then| w.way = then;
        if (w.begun and before > StrokeSegment.corner) w.run += 1;
        w.begun = true;
        var it: StrokeSegment = .of(a, b, .{ w.bend(before), w.bend(w.turn) });
        it.run = w.run;
        return it;
    }

    /// Past segments of no length, and those with a NaN: they draw nothing. The direction of the one it stops at.
    fn skip(w: *StrokeWalk) ?[2]f32 {
        while (w.i < w.count) : (w.i += 1) if (w.direction(w.i)) |way| return way;
        return null;
    }

    fn last(w: *const StrokeWalk) [2]f32 {
        var i = w.count;
        while (i > 0) {
            i -= 1;
            if (w.direction(i)) |way| return way;
        }
        return w.way;
    }

    fn direction(w: *const StrokeWalk, i: usize) ?[2]f32 {
        return wayFrom(w.at(i), w.at(i + 1));
    }

    /// The direction from `a` to `b`. Null when they are the same, or one is a NaN.
    fn wayFrom(a: [2]f32, b: [2]f32) ?[2]f32 {
        const dx = b[0] - a[0];
        const dy = b[1] - a[1];
        const len2 = dx * dx + dy * dy;
        if (!(len2 > 0)) return null;
        const len = @sqrt(len2);
        return .{ dx / len, dy / len };
    }

    fn at(w: *const StrokeWalk, i: usize) [2]f32 {
        return w.m.apply(w.contour[if (i < w.contour.len) i else 0]);
    }

    fn loops(w: *const StrokeWalk) bool {
        return w.closed and w.contour.len > 2;
    }

    /// How far a line turns from one direction to the next: 0 straight on, 2 back the way it came.
    fn between(a: [2]f32, b: [2]f32) f32 {
        const dx = a[0] - b[0];
        const dy = a[1] - b[1];
        return @sqrt(dx * dx + dy * dy);
    }

    /// The outer edge goes round the end of a segment on a circle of `half`, but no further than the line turns.
    fn bend(w: *const StrokeWalk, turn: f32) f32 {
        return @min(turn, 1 / w.half, 1);
    }
};

/// The nearest segment to each pixel of a part of a stroke.
///
/// A segment at a time, on the few pixels it can reach: an icon is some sixty short pieces of curve, and to look for
/// those near each row took longer than to draw them (2026-12-24).
const StrokeTile = struct {
    /// The most columns at a time.
    const side = 256;
    /// The most pixels at a time, so that they stay in a core's own cache.
    const most = 8 * 1024;

    square: []f32,
    long: []f32,
    bend: []f32,
    /// What there is instead when it has more than one run: the parts of a `Meeting`.
    meeting: ?[7][*]f32 = null,
    /// The columns of each row that a segment reached.
    from: [most / 32]u16 = undefined,
    to: [most / 32]u16 = undefined,
    x0: f32,
    y0: f32,
    w: u32,
    h: u32,
    stride: u32,
    reach: f32,

    fn strideOf(w: u32) u32 {
        // A step may go past the last column.
        return std.mem.alignForward(u32, w, lanes) + lanes;
    }

    fn rowsFor(w: u32) u32 {
        return @min(most / strideOf(w), most / 32);
    }

    fn init(scratch: *Scratch, x0: u32, y0: u32, w: u32, h: u32, half: f32, runs: bool) StrokeTile {
        const stride = strideOf(w);
        const n = @as(usize, stride) * h;
        var t: StrokeTile = .{
            .square = scratch.mask[0..n],
            .long = scratch.mask[n..][0..n],
            .bend = scratch.mask[2 * n ..][0..n],
            .x0 = @floatFromInt(x0),
            .y0 = @floatFromInt(y0),
            .w = w,
            .h = h,
            .stride = stride,
            // A segment whose box is farther than this from a pixel's middle can't reach it: it is at least as far
            // as the gap along either axis, and a line covers nothing past half its width and `diagonal`. The rest is
            // room for rounding, more of it where an f32 has few digits left after the point.
            .reach = half + if (@max(x0, y0) < 4096) @as(f32, 0.75) else 1.5,
        };
        // The others are written where a segment comes near.
        if (runs) {
            var all: [7][*]f32 = undefined;
            for (&all, 0..) |*part, i| part.* = scratch.mask[i * n ..][0..n].ptr;
            for ([_]usize{ 0, 1, 4, 5 }) |i| @memset(all[i][0..n], std.math.inf(f32));
            @memset(all[3][0..n], -1);
            t.meeting = all;
        } else @memset(t.square, std.math.inf(f32));
        @memset(t.from[0..h], std.math.maxInt(u16));
        @memset(t.to[0..h], 0);
        return t;
    }

    /// The first and the last but one of `n` pixels whose middles lie within `reach` of `lo` to `hi`, from `at` on.
    fn within(lo: f32, hi: f32, reach: f32, at: f32, n: u32) [2]u32 {
        const most_: f32 = @floatFromInt(n);
        // The other way round for a NaN, which reaches nothing.
        const first = @ceil(lo - reach - 0.5 - at);
        const end = @floor(hi + reach - 0.5 - at) + 1;
        if (!(first < most_ and end > 0 and first < end)) return .{ 0, 0 };
        return .{ @intFromFloat(@max(first, 0)), @intFromFloat(@min(end, most_)) };
    }

    /// Puts a segment where it is nearer than what is there.
    fn add(t: *StrokeTile, segment: *const StrokeSegment) void {
        // A copy, so that the compiler knows that what is written can't change it.
        const s = segment.*;
        const x0, const x1 = within(s.x0, s.x1, t.reach, t.x0, t.w);
        const y0, const y1 = within(s.y0, s.y1, t.reach, t.y0, t.h);
        if (x0 >= x1) return;
        const first = @as(Floats, @splat(t.x0 + @as(f32, @floatFromInt(x0)))) + @as(Floats, @floatFromInt(std.simd.iota(i32, lanes))) + @as(Floats, @splat(0.5));
        for (y0..y1) |y| {
            t.from[y] = @min(t.from[y], @as(u16, @intCast(x0)));
            t.to[y] = @max(t.to[y], @as(u16, @intCast(x1)));
            const py = t.y0 + @as(f32, @floatFromInt(y)) + 0.5;
            const at = y * t.stride + x0;
            const n = std.mem.alignForward(usize, x1 - x0, lanes);
            const square = t.square[at..][0..n];
            const long = t.long[at..][0..n];
            const bend = t.bend[at..][0..n];
            var px = first;
            var i: usize = 0;
            if (t.meeting) |all| {
                while (i < n) : (i += lanes) {
                    var m = meetingAt(all, at + i);
                    m.take(&s, px, py);
                    px += @splat(lanes);
                    for ([_]Floats{ m.first.x, m.first.y, m.first.bend, m.run, m.other.x, m.other.y, m.other.bend }, all) |v, to| to[at + i ..][0..lanes].* = v;
                }
                continue;
            }
            while (i < n) : (i += lanes) {
                const it = s.from(Floats, px, py);
                px += @splat(lanes);
                const had: Floats = square[i..][0..lanes].*;
                const nearer = it.square < had;
                square[i..][0..lanes].* = @select(f32, nearer, it.square, had);
                long[i..][0..lanes].* = @select(f32, nearer, it.long, @as(Floats, long[i..][0..lanes].*));
                bend[i..][0..lanes].* = @select(f32, nearer, it.bend, @as(Floats, bend[i..][0..lanes].*));
            }
        }
    }

    inline fn meetingAt(all: [7][*]const f32, at: usize) Meeting(Floats) {
        var v: [7]Floats = undefined;
        for (&v, all) |*to, from| to.* = from[at..][0..lanes].*;
        return .{ .first = .{ .x = v[0], .y = v[1], .bend = v[2] }, .run = v[3], .other = .{ .x = v[4], .y = v[5], .bend = v[6] } };
    }

    /// How much of each pixel of row `y` the line covers, from the first column it returns up to the second.
    fn covers(t: *const StrokeTile, y: usize, out: *[side + lanes]u8, half: f32) [2]usize {
        const from: usize = t.from[y];
        const to: usize = t.to[y];
        if (from >= to) return .{ 0, 0 };
        const beyond: Floats = @splat((half + diagonal) * (half + diagonal));
        const at = y * t.stride;
        var i = from;
        if (t.meeting) |all| {
            while (i < to) : (i += lanes) {
                const m = meetingAt(all, at + i);
                const near = m.first.square() < beyond;
                out[i..][0..lanes].* = if (@reduce(.Or, near)) @select(u8, near, bytesOf(m.cover(half)), @as(PerPixel, @splat(0))) else @splat(0);
            }
            return .{ from, to };
        }
        while (i < to) : (i += lanes) {
            const square: Floats = t.square[at + i ..][0..lanes].*;
            const near = square < beyond;
            if (!@reduce(.Or, near)) {
                out[i..][0..lanes].* = @splat(0);
                continue;
            }
            // Where no segment came near, the other two were never written.
            const l: FromLine(Floats) = .{ .square = square, .long = t.long[at + i ..][0..lanes].*, .bend = t.bend[at + i ..][0..lanes].* };
            out[i..][0..lanes].* = @select(u8, near, bytesOf(l.cover(half)), @as(PerPixel, @splat(0)));
        }
        return .{ from, to };
    }
};

/// The segments `strokePlain` measures, in its order, or null if there are more than `out` holds. What `StrokeWalk`
/// gives, with each point put in its place once.
fn strokeSegments(m: Mapping, points: []const [2]f32, ends: []const u32, closed: bool, half: f32, out: []StrokeSegment) ?[]StrokeSegment {
    const w: StrokeWalk = .{ .m = m, .points = points, .ends = ends, .closed = closed, .half = half };
    const round = w.bend(StrokeWalk.round);
    var n: usize = 0;
    var run: f32 = -1;
    var start: usize = 0;
    for (ends) |end_raw| {
        const end = @min(end_raw, points.len);
        if (end <= start) continue;
        const contour = points[start..end];
        start = end;
        run += 1;
        const loops = closed and contour.len > 2;
        const begin = n;
        const origin = m.apply(contour[0]);
        var a = origin;
        var first: [2]f32 = undefined;
        var before: [2]f32 = undefined;
        for (1..contour.len + @intFromBool(loops)) |i| {
            const b = if (i < contour.len) m.apply(contour[i]) else origin;
            defer a = b;
            const way = StrokeWalk.wayFrom(a, b) orelse continue;
            if (n == out.len or farOff(a, b)) return null;
            const turn = if (n == begin) StrokeWalk.round else StrokeWalk.between(before, way);
            const bend = w.bend(turn);
            if (n == begin) {
                first = way;
            } else {
                out[n - 1].bend[1] = bend;
                if (turn > StrokeSegment.corner) run += 1;
            }
            out[n] = .of(a, b, .{ bend, round });
            out[n].run = run;
            n += 1;
            before = way;
        }
        if (n == begin) {
            // One point, or the same one again and again: a dot.
            if (n == out.len or farOff(origin, origin)) return null;
            out[n] = .of(origin, origin, .{ round, round });
            out[n].run = run;
            n += 1;
        } else if (loops) {
            const bend = w.bend(StrokeWalk.between(before, first));
            out[begin].bend[0] = bend;
            out[n - 1].bend[1] = bend;
        }
    }
    return out[0..n];
}

/// A mapped point too far out for culling: `StrokeSegment.from` finds the near end as `a + (b - a)`,
/// which past about 2^25 lands more than the cull's pixel of room away (a review measured 4 px
/// at 1e8). Strokes with one go the plain way. NaN is not far: the cull keeps NaN segments.
fn farOff(a: [2]f32, b: [2]f32) bool {
    const all: @Vector(4, f32) = .{ a[0], a[1], b[0], b[1] };
    return @reduce(.Or, @abs(all) > @as(@Vector(4, f32), @splat(1 << 22)));
}

/// The rows of a box shape as whole-pixel rectangles, for a Wayland region (blur behind, input,
/// opaque): a row's pixels are in when their centres are inside the shape. Rows with the same
/// extent share one rectangle. `rect` is in logical pixels and so are the answers, since regions are
/// in surface coordinates.
pub const ShapeRows = struct {
    shape: Shape,
    clip: DeviceRect,
    y: i32,
    last: ?DeviceRect = null,

    /// The rows of the shape that lie in `clip`, cut to it.
    pub fn init(rect: Rect, radius: f32, exponent: f32, clip: DeviceRect) ShapeRows {
        const d = rect.snap(.one);
        const seen = d.meet(clip);
        return .{ .shape = .init(d, radius, exponent), .clip = seen, .y = if (seen.isEmpty()) seen.y1 else seen.y0 };
    }

    /// The next rectangle, from the top down, or null after the last.
    pub fn next(r: *ShapeRows) ?DeviceRect {
        while (r.y < r.clip.y1) {
            const y = r.y;
            const half = r.shape.halfWidthAt(@as(f32, @floatFromInt(y)) + 0.5 - r.shape.cy);
            // Pixel centres inside: |x + 0.5 - cx| <= half.
            const x0 = @max(geom.toInt(@ceil(r.shape.cx - half - 0.5)), r.clip.x0);
            const x1 = @min(geom.toInt(@floor(r.shape.cx + half - 0.5)) + 1, r.clip.x1);
            r.y += 1;
            const before = r.last;
            if (before) |b| if (b.x0 == x0 and b.x1 == x1 and b.y1 == y) {
                r.last.?.y1 = y + 1;
                continue;
            };
            r.last = if (x1 > x0) .{ .x0 = x0, .y0 = y, .x1 = x1, .y1 = y + 1 } else null;
            if (before) |b| return b;
        }
        defer r.last = null;
        return r.last;
    }
};

/// `ShapeRows` into `out`. Returns the part of `out` used; a shape that needs more rectangles than
/// `out` holds gets its last one stretched to the bottom (a little more blur, never less).
pub fn shapeRegion(rect: Rect, radius: f32, exponent: f32, out: []DeviceRect) []DeviceRect {
    if (out.len == 0) return out[0..0];
    var rows: ShapeRows = .init(rect, radius, exponent, .everything);
    var n: usize = 0;
    while (rows.next()) |r| {
        if (n == out.len) {
            out[n - 1] = out[n - 1].join(r);
            continue;
        }
        out[n] = r;
        n += 1;
    }
    return out[0..n];
}

const testing = std.testing;

fn testCanvas(px: []u32, w: usize, h: usize, format: Format, scale: Scale) Canvas {
    var c: Canvas = .init(px, w, h, format, scale);
    c.clear(c.whole(), if (format == .xrgb8888) Color.black else Color.transparent);
    return c;
}

test "a box fills its middle and leaves its corner" {
    var px: [20 * 20]u32 = undefined;
    var c = testCanvas(&px, 20, 20, .xrgb8888, .one);
    // lull's test, with lull's circular corners: the very corner pixel stays clear.
    c.box(.{ .x = 2, .y = 2, .w = 16, .h = 16 }, .{ .radius = 6, .exponent = circle_exponent, .fill = .white });
    try testing.expectEqual(@as(u32, 0xffffffff), px[10 * 20 + 10]);
    try testing.expectEqual(@as(u32, 0xff000000), px[2 * 20 + 2]);
    try testing.expectEqual(@as(u32, 0xffffffff), px[2 * 20 + 10]);
}

test "the clip keeps drawing inside it" {
    var px: [20 * 20]u32 = undefined;
    var c = testCanvas(&px, 20, 20, .argb8888, .one);
    c.clip = .{ .x0 = 0, .y0 = 0, .x1 = 10, .y1 = 20 };
    c.box(.{ .x = 0, .y = 0, .w = 20, .h = 20 }, .{ .fill = .white });
    try testing.expectEqual(@as(u32, 0xffffffff), px[5 * 20 + 5]);
    try testing.expectEqual(@as(u32, 0), px[5 * 20 + 15]);
}

test "a G2 corner is fuller than a circle's and both are cut at the very corner" {
    const d: DeviceRect = .{ .x0 = 0, .y0 = 0, .x1 = 100, .y1 = 100 };
    const g2 = Shape.init(d, 40, g2_exponent);
    const g1 = Shape.init(d, 40, circle_exponent);
    // 30% into the radius on the diagonal: inside G2, outside a circle (ryos's test).
    try testing.expect(g2.distance(10, 10) < 0);
    try testing.expect(g1.distance(10, 10) > 0);
    try testing.expect(g2.distance(0.5, 0.5) > 0);
    // The circle's distance is exact.
    try testing.expectApproxEqAbs(@as(f32, 40 * std.math.sqrt2 - 40), g1.distance(0, 0), 1e-3);
    // Mid-edge is in, just outside is out.
    try testing.expect(g2.distance(50, 0.1) < 0 and g2.distance(50, -0.1) > 0);
}

test "the distance estimate is within a tenth of a pixel near a G2 corner" {
    // Walk along the corner curve and step out along the normal by 0.5 px: the estimate should say 0.5.
    const s = Shape.init(.{ .x0 = 0, .y0 = 0, .x1 = 200, .y1 = 200 }, 60, g2_exponent);
    var i: usize = 1;
    while (i < 20) : (i += 1) {
        const t = @as(f32, @floatFromInt(i)) / 20 * std.math.pi / 2;
        // A point on |u|^5 + |v|^5 = 1 in the top-left corner's frame.
        const u = std.math.pow(f32, @cos(t), 2.0 / 5.0);
        const v = std.math.pow(f32, @sin(t), 2.0 / 5.0);
        const x = s.cx - (s.hw - s.r) - s.r * u;
        const y = s.cy - (s.hh - s.r) - s.r * v;
        const gx = std.math.pow(f32, u, 4);
        const gy = std.math.pow(f32, v, 4);
        const len = @sqrt(gx * gx + gy * gy);
        const d = s.distance(x - 0.5 * gx / len, y - 0.5 * gy / len);
        try testing.expectApproxEqAbs(@as(f32, 0.5), d, 0.1);
    }
}

/// How far a picture of white on black is from the true shape, in levels of 255: at most, and on average over the
/// pixels on an edge. `inside(context, x, y)` is asked at 16 × 16 places in each pixel.
fn offFrom(c: *const Canvas, context: anytype, comptime inside: fn (@TypeOf(context), f32, f32) bool) [2]f32 {
    var most: f32 = 0;
    var sum: f32 = 0;
    var edges: f32 = 0;
    for (0..c.height) |y| for (0..c.width) |x| {
        var n: f32 = 0;
        for (0..16) |j| for (0..16) |i| {
            const px = @as(f32, @floatFromInt(x)) + (@as(f32, @floatFromInt(i)) + 0.5) / 16;
            const py = @as(f32, @floatFromInt(y)) + (@as(f32, @floatFromInt(j)) + 0.5) / 16;
            n += @floatFromInt(@intFromBool(inside(context, px, py)));
        };
        const off = @abs(@as(f32, @floatFromInt(c.pixels[y * c.stride + x] & 0xff)) - n * 255 / 256);
        most = @max(most, off);
        if (n > 0 and n < 256) {
            edges += 1;
            sum += off;
        }
    };
    return .{ most, sum / @max(edges, 1) };
}

test "round corners cover the area they really cover" {
    var px: [64 * 64]u32 = undefined;
    var c: Canvas = .init(&px, 64, 64, .xrgb8888, .one);
    c.tone = .plain;
    const Truth = struct {
        side: f32,
        r: f32,
        e: f32,
        fn inside(s: @This(), x: f32, y: f32) bool {
            const h = s.side / 2;
            const u = @max(@abs(x - 2 - h) - (h - s.r), 0) / s.r;
            const v = @max(@abs(y - 2 - h) - (h - s.r), 0) / s.r;
            return @abs(x - 2 - h) < h and @abs(y - 2 - h) < h and std.math.pow(f64, u, s.e) + std.math.pow(f64, v, s.e) < 1;
        }
    };
    // Half a pixel less the distance, which this did until 2026-12-24, was up to 19 levels off, and 3 to 9 on average.
    for ([_]f32{ circle_exponent, 2.3784, 3, 4, g2_exponent }) |e| for ([_]f32{ 4, 6, 8, 10, 12.5, 16, 24 }) |r| {
        const shape: Truth = .{ .side = 56, .r = r, .e = e };
        c.clear(c.whole(), .black);
        c.box(.{ .x = 2, .y = 2, .w = 56, .h = 56 }, .{ .radius = r, .exponent = e, .fill = .white });
        const most, const mean = offFrom(&c, shape, Truth.inside);
        errdefer std.debug.print("radius {d}, exponent {d}: {d} at most, {d} on average\n", .{ r, e, most, mean });
        try testing.expect(most <= 6 and mean <= @as(f32, if (r < 5) 4.5 else 1.6));
    };
    // Whole circles, as small as a dot.
    for (3..30) |side| {
        const w: f32 = @floatFromInt(side);
        const shape: Truth = .{ .side = w, .r = w / 2, .e = circle_exponent };
        c.clear(c.whole(), .black);
        c.box(.{ .x = 2, .y = 2, .w = w, .h = w }, .{ .radius = w / 2, .exponent = circle_exponent, .fill = .white });
        const most, const mean = offFrom(&c, shape, Truth.inside);
        errdefer std.debug.print("circle of {d}: {d} at most, {d} on average\n", .{ side, most, mean });
        try testing.expect(most <= 7 and mean <= @as(f32, if (side < 6) 6.5 else 1.2));
    }
}

test "a dot is drawn where it is, and one around the same point sits in its middle" {
    var px: [40 * 40]u32 = undefined;
    var c: Canvas = .init(&px, 40, 40, .xrgb8888, .one);
    c.tone = .plain;
    const Truth = struct {
        x: f32,
        y: f32,
        r: f32,
        hole: f32,
        fn inside(s: @This(), x: f32, y: f32) bool {
            const from = std.math.hypot(x - s.x, y - s.y);
            return from < s.r and from >= s.hole;
        }
    };
    var prng: std.Random.DefaultPrng = .init(2027_01_01);
    const r = prng.random();
    for (0..60) |_| {
        const dot: Truth = .{ .x = 18 + r.float(f32) * 3, .y = 18 + r.float(f32) * 3, .r = 4 + r.float(f32) * 12, .hole = 0 };
        c.clear(c.whole(), .black);
        c.circle(dot.x, dot.y, dot.r, .white);
        const most, const mean = offFrom(&c, dot, Truth.inside);
        errdefer std.debug.print("{any}: {d} at most, {d} on average\n", .{ dot, most, mean });
        // On whole pixels it was up to 190 off.
        try testing.expect(most <= 8 and mean <= 2);
    }
    // Watchtower's mark on a graph.
    const ring: Truth = .{ .x = 20.5, .y = 20.4, .r = 5, .hole = 3.2 };
    c.clear(c.whole(), .black);
    c.circle(ring.x, ring.y, ring.r, .white);
    c.circle(ring.x, ring.y, ring.hole, .black);
    const most, _ = offFrom(&c, ring, Truth.inside);
    try testing.expect(most <= 12);
}

test "a box between pixels, small or big, paints what painting each pixel alone paints" {
    var prng: std.Random.DefaultPrng = .init(2027_01_01_2);
    const r = prng.random();
    const w = 220;
    const h = 170;
    const a = try testing.allocator.alloc(u32, w * h);
    defer testing.allocator.free(a);
    const b = try testing.allocator.alloc(u32, w * h);
    defer testing.allocator.free(b);
    for (0..400) |_| {
        const scale: Scale = .{ .per120 = ([_]u32{ 120, 150, 180, 240 })[r.uintLessThan(usize, 4)] };
        const side = 1 + r.float(f32) * 80;
        const long = if (r.boolean()) side else side * (1 + r.float(f32) * 0.6);
        const rect: Rect = .{ .x = r.float(f32) * 6 - 2, .y = r.float(f32) * 6 - 2, .w = long, .h = side };
        const style: BoxStyle = .{
            .radius = if (r.uintLessThan(u8, 4) == 0) side * r.float(f32) / 2 else side / 2,
            .exponent = ([_]f32{ circle_exponent, 1.3, 3.3, 4, g2_exponent, 20 })[r.uintLessThan(usize, 6)],
            .fill = Color.hex(0x3060ff).withAlpha(if (r.boolean()) 1 else 0.7),
            .border = .{ .width = if (r.boolean()) 0 else r.float(f32) * 3, .color = .white },
        };
        for (a, b) |*x, *y| {
            x.* = r.int(u32) | 0xff000000;
            y.* = x.*;
        }
        var ca: Canvas = .init(a, w, h, .argb8888, scale);
        var cb: Canvas = .init(b, w, h, .argb8888, scale);
        const shape: Shape = .between(rect, scale, style.radius, style.exponent);
        const bw = @min(scale.line(style.border.width), @min(shape.hw, shape.hh));
        const fill = style.fill.premultiplied();
        const edge = if (bw > 0) style.border.inks(fill, 0, 1).at(0) else Premul.zero;
        for (0..h) |y| for (0..w) |x| {
            const at = shape.near(@as(f32, @floatFromInt(x)) + 0.5, @as(f32, @floatFromInt(y)) + 0.5, bw);
            const cover = at.cover(0);
            if (cover > 0) ca.blendPart(x, y, colorPlain(fill, edge, bw, at, cover), color_mod.byte(cover));
        };
        cb.boxBetween(rect, style, null);
        try testing.expectEqualSlices(u32, a, b);
    }
}

test "lines, dots and rings cover the area they really cover" {
    var px: [40 * 40]u32 = undefined;
    var c: Canvas = .init(&px, 40, 40, .xrgb8888, .one);
    c.tone = .plain;
    const Line = struct {
        a: [2]f32,
        b: [2]f32,
        half: f32,
        fn inside(l: @This(), x: f32, y: f32) bool {
            const dx = l.b[0] - l.a[0];
            const dy = l.b[1] - l.a[1];
            const len2 = dx * dx + dy * dy;
            const t = if (len2 > 0) std.math.clamp(((x - l.a[0]) * dx + (y - l.a[1]) * dy) / len2, 0, 1) else 0;
            return std.math.hypot(l.a[0] + dx * t - x, l.a[1] + dy * t - y) < l.half;
        }
    };
    const Ring = struct {
        r: f32,
        half: f32,
        fn inside(o: @This(), x: f32, y: f32) bool {
            return @abs(std.math.hypot(x - 20.3, y - 19.8) - o.r) < o.half;
        }
    };
    const all: Rect = .{ .x = 0, .y = 0, .w = 40, .h = 40 };
    var rng: std.Random.DefaultPrng = .init(2026_12_24);
    const r = rng.random();
    for ([_]f32{ 1, 1.5, 2, 3, 5 }) |width| {
        // How far its round ends may be off: they are hard to tell when smaller than a pixel.
        const ends_off: f32 = if (width < 1.5) 45 else if (width < 2) 20 else 13;
        for (0..40) |_| {
            const turn = r.float(f32) * std.math.tau;
            const far = 4 + r.float(f32) * 12;
            const a: [2]f32 = .{ 20 + r.float(f32), 20 + r.float(f32) };
            const line: Line = .{ .a = a, .b = .{ a[0] + far * @cos(turn), a[1] + far * @sin(turn) }, .half = width / 2 };
            c.clear(c.whole(), .black);
            c.stroke(all, .{ 40, 40 }, &.{ line.a, line.b }, &.{2}, false, width, .white);
            const most, const mean = offFrom(&c, line, Line.inside);
            errdefer std.debug.print("a line of {d}: {d} at most, {d} on average\n", .{ width, most, mean });
            try testing.expect(most <= ends_off and mean <= @as(f32, if (width < 1.5) 7 else 3.5));
        }
        const dot: Line = .{ .a = .{ 20.3, 19.6 }, .b = .{ 20.3, 19.6 }, .half = width / 2 };
        c.clear(c.whole(), .black);
        c.stroke(all, .{ 40, 40 }, &.{dot.a}, &.{1}, false, width, .white);
        const most, const mean = offFrom(&c, dot, Line.inside);
        errdefer std.debug.print("a dot of {d}: {d} at most, {d} on average\n", .{ width, most, mean });
        try testing.expect(most <= ends_off and mean <= @as(f32, if (width < 1.5) 16 else 3));
        // A ring of many short lines, whose outer edge runs round the ends of them all.
        for ([_]f32{ 5, 9, 16 }) |radius| for ([_]usize{ 24, 48, 96, 200 }) |n| {
            var points: [200][2]f32 = undefined;
            for (points[0..n], 0..) |*p, i| {
                const at = @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(n)) * std.math.tau;
                p.* = .{ 20.3 + radius * @cos(at), 19.8 + radius * @sin(at) };
            }
            c.clear(c.whole(), .black);
            c.stroke(all, .{ 40, 40 }, points[0..n], &.{@intCast(n)}, true, width, .white);
            const ring_most, const ring_mean = offFrom(&c, Ring{ .r = radius, .half = width / 2 }, Ring.inside);
            // How far a line between two points is inside the ring.
            const flat = radius * (1 - @cos(std.math.pi / @as(f32, @floatFromInt(n)))) * 255;
            errdefer std.debug.print("a ring of {d}, {d} thick, of {d} lines: {d} at most, {d} on average, {d} for the lines\n", .{ radius, width, n, ring_most, ring_mean, flat });
            try testing.expect(ring_most <= 12 + flat and ring_mean <= 2 + flat);
        };
    }
}

test "a 1 px border is one solid device pixel at 1.25×" {
    var px: [30 * 30]u32 = undefined;
    var c = testCanvas(&px, 30, 30, .xrgb8888, .{ .per120 = 150 });
    c.box(.{ .x = 2.3, .y = 2.3, .w = 16, .h = 16 }, .{ .fill = .black, .border = .{ .width = 1, .color = .white } });
    // x0 = round(2.875) = 3: column 3 is the border, column 4 is fill.
    try testing.expectEqual(@as(u32, 0xffffffff), px[12 * 30 + 3]);
    try testing.expectEqual(@as(u32, 0xff000000), px[12 * 30 + 4]);
    try testing.expectEqual(@as(u32, 0xff000000), px[12 * 30 + 2]);
}

test "where a rounded box's fill meets its border, nothing of the background shows through" {
    var px: [40 * 40]u32 = undefined;
    var c: Canvas = .init(&px, 40, 40, .xrgb8888, .one);
    c.clear(c.whole(), .hex(0x0000ff));
    const rect: Rect = .{ .x = 2, .y = 2, .w = 36, .h = 36 };
    const bw = 3;
    c.box(rect, .{ .radius = 14, .fill = .hex(0xff0000), .border = .{ .width = bw, .color = .hex(0x00ff00) } });
    // The fill and the border cover parts of these pixels that don't overlap; together the whole
    // pixel. Two blends one after the other let 25% of the blue through at an even split (zui
    // review 2026-12-09); one blend of the sum lets none.
    const shape = c.shapeOf(rect, 14, g2_exponent);
    var seam: usize = 0;
    for (0..40) |y| for (0..40) |x| {
        const at = shape.near(@as(f32, @floatFromInt(x)) + 0.5, @as(f32, @floatFromInt(y)) + 0.5, bw);
        const inner = at.cover(bw);
        if (at.cover(0) < 1 or inner <= 0.05 or inner >= 0.95) continue;
        seam += 1;
        try testing.expect(px[y * 40 + x] & 0xff <= 1);
    };
    try testing.expect(seam > 4);
}

test "blending is premultiplied source-over in both formats" {
    // ryos's test: half white over opaque black, then half red over nothing.
    try testing.expectEqual(@as(u32, 0xff808080), over(.argb8888, 0xff000000, Color.white.withAlpha(0.5).premultiplied()));
    try testing.expectEqual(@as(u32, 0x80800000), over(.argb8888, 0, Color.hex(0xff0000).withAlpha(0.5).premultiplied()));
    // XRGB keeps its alpha byte at 0xff.
    try testing.expectEqual(@as(u32, 0xff800000), over(.xrgb8888, 0, Color.hex(0xff0000).withAlpha(0.5).premultiplied()));
}

test "solid fills stay inside unaligned clips, including short lines and row padding" {
    const width = 7 * lanes;
    const stride = width + 3;
    var pixels: [stride * 4]u32 = undefined;
    var want: [pixels.len]u32 = undefined;
    const bg = Color.hexAlpha(0x3478bc, 0.5);
    const ink = Color.hex(0xaccafe);
    for ([_]Format{ .argb8888, .xrgb8888 }) |format| {
        var c = Canvas.init(&pixels, width, 4, format, .one);
        c.stride = stride;
        const cleared: u32 = if (format == .xrgb8888) 0xff3478bc else bg.pixel();
        for (0..lanes) |start| for (0..6 * lanes + 1) |len| {
            @memset(&want, 0x12345678);
            pixels = want;
            c.clip = .sized(@intCast(start), 1, @intCast(len), 2);
            c.clear(c.whole(), bg);
            for (1..3) |y| @memset(want[y * stride + start ..][0..len], cleared);
            try testing.expectEqualSlices(u32, &want, &pixels);
            c.fillRect(c.whole(), ink);
            for (1..3) |y| @memset(want[y * stride + start ..][0..len], ink.premultiplied().pixel());
            try testing.expectEqualSlices(u32, &want, &pixels);
        };
    }
}

test "the vector blends give what over gives, pixel for pixel" {
    // Lines of two vector steps and a tail, so the scalar tail is checked too.
    const n = 2 * lanes + 3;
    for ([_]Format{ .argb8888, .xrgb8888 }) |format| {
        // One colour on a span: every alpha with every channel value up to it, over destination
        // bytes that differ in every pixel and channel.
        for (0..256) |a| for (0..a + 1) |ch| {
            const src: Premul = .{ .r = @intCast(ch), .g = @intCast(ch / 2), .b = @intCast(a - ch), .a = @intCast(a) };
            var want: [n]u32 = undefined;
            var got: [n]u32 = undefined;
            for (&want, &got, 0..) |*w, *g, k| {
                w.* = @truncate((a * 131 + ch * 7 + k * 2654435761) | 0);
                g.* = w.*;
            }
            for (&want) |*w| w.* = over(format, w.*, src);
            overSpan(format, &got, src);
            try testing.expectEqualSlices(u32, &want, &got);
        };
        // A row of pixels: each lane its own alpha, so each must take its own pixel's alpha.
        // Channels above alpha (not validly premultiplied) are in here too: both saturate.
        var seed: u32 = 1;
        for (0..4096) |_| {
            var src: [n]u32 = undefined;
            var want: [n]u32 = undefined;
            var got: [n]u32 = undefined;
            for (&src, &want, &got) |*s, *w, *g| {
                seed = seed *% 1664525 +% 1013904223;
                s.* = seed;
                seed = seed *% 1664525 +% 1013904223;
                w.* = seed;
                g.* = seed;
            }
            // Some opaque and some clear pixels among them.
            src[1] |= 0xff000000;
            src[lanes] &= 0x00ffffff;
            for (&want, src) |*w, s| w.* = over(format, w.*, .fromPixel(s));
            overRow(format, &got, &src);
            try testing.expectEqualSlices(u32, &want, &got);
        }
        // A glyph's row: one colour times each coverage byte. Every coverage in every lane, with
        // runs of 0 (whole vector steps skipped, and lone lanes kept exactly, alpha byte and all).
        for (0..256) |a| for ([_]u8{ 0, 1, 77, 128, 254, 255 }) |cov_a| {
            const color: Premul = .{ .r = @intCast(a / 3), .g = @intCast(a), .b = @intCast(a / 2), .a = @intCast(a) };
            var cov: [n]u8 = undefined;
            var want: [n]u32 = undefined;
            var got: [n]u32 = undefined;
            for (&cov, &want, &got, 0..) |*v, *w, *g, k| {
                v.* = if (k % 5 == 0) 0 else if (k < lanes) cov_a else @truncate(a + k * 29);
                // Alpha bytes that aren't 0xff, so an XRGB pixel the glyph misses must stay so.
                w.* = @truncate((a * 2654435761) ^ (k * 0x9e3779b9));
                g.* = w.*;
            }
            for (&want, cov) |*w, v| {
                if (v != 0) w.* = over(format, w.*, if (v == 255) color else color.scale(v));
            }
            maskRow(format, &got, &cov, color);
            try testing.expectEqualSlices(u32, &want, &got);
        };
        for (0..256) |a| {
            var src: [n]u32 = undefined;
            var want: [n]u32 = undefined;
            var got: [n]u32 = undefined;
            for (&src, &want, &got, 0..) |*s, *w, *g, k| {
                const al: u32 = @intCast((a + 37 * k) % 256);
                s.* = al << 24 | (al * @as(u32, @intCast(k)) / n) << 16 | (al / 2) << 8 | al;
                w.* = @truncate(a *% 0x01010101 +% k *% 0x00102030);
                g.* = w.*;
            }
            for (&want, src) |*w, s| w.* = over(format, w.*, .fromPixel(s));
            overRow(format, &got, &src);
            try testing.expectEqualSlices(u32, &want, &got);
        }
    }
}

test "every ARGB pixel stays premultiplied after layered drawing" {
    var px: [40 * 30]u32 = undefined;
    var c = testCanvas(&px, 40, 30, .argb8888, .{ .per120 = 180 });
    c.shadow(.{ .x = 4, .y = 4, .w = 16, .h = 10 }, 4, g2_exponent, .{ .dy = 2, .blur = 6, .color = Color.black.withAlpha(0.5) });
    c.box(.{ .x = 4, .y = 4, .w = 16, .h = 10 }, .{ .radius = 4, .fill = Color.hex(0x203040).withAlpha(0.6), .border = .{ .width = 1, .color = Color.white.withAlpha(0.1) } });
    var g: Gradient = .{ .rect = .{ .x = 4, .y = 4, .w = 16, .h = 10 }, .radius = 4, .angle = 160, .stop_count = 3 };
    g.stops[0] = .{ .at = 0, .color = Color.white.withAlpha(0.06) };
    g.stops[1] = .{ .at = 0.4, .color = Color.white.withAlpha(0.015) };
    g.stops[2] = .{ .at = 0.65, .color = Color.white.withAlpha(0) };
    c.gradient(g);
    for (px) |v| {
        const p = Premul.fromPixel(v);
        try testing.expect(p.r <= p.a and p.g <= p.a and p.b <= p.a);
    }
}

test "a shadow is darkest near the box, fades out, and leaves the box alone" {
    var px: [60 * 60]u32 = undefined;
    var c = testCanvas(&px, 60, 60, .argb8888, .one);
    const rect: Rect = .{ .x = 15, .y = 15, .w = 30, .h = 30 };
    c.shadow(rect, 6, g2_exponent, .{ .blur = 12, .color = .black });
    const alpha = struct {
        fn at(p: []const u32, x: usize, y: usize) u32 {
            return p[y * 60 + x] >> 24;
        }
    }.at;
    try testing.expectEqual(@as(u32, 0), alpha(&px, 30, 30)); // under the box: left out
    try testing.expect(alpha(&px, 13, 30) > alpha(&px, 8, 30));
    try testing.expect(alpha(&px, 8, 30) > alpha(&px, 4, 30));
    // Half the box's edge strength right at its edge, as a Gaussian of a straight edge gives.
    try testing.expectApproxEqAbs(@as(f32, 127), @as(f32, @floatFromInt(alpha(&px, 14, 30))), 20);
    try testing.expectEqual(@as(u32, 0), alpha(&px, 0, 0));
}

test "the blurred box sums to its area" {
    // A Gaussian keeps the total: integrate the shadow of a 10 × 10 box with sigma 3.
    const b: Blurred = .{ .cx = 0, .cy = 0, .hw = 5, .hh = 5, .r = 3, .e = g2_exponent, .sigma = 3 };
    var total: f32 = 0;
    var y: f32 = -20;
    while (y < 20) : (y += 0.5) {
        var x: f32 = -20;
        while (x < 20) : (x += 0.5) total += b.value(x, y) * 0.25;
    }
    const shape: Shape = .{ .cx = 0, .cy = 0, .hw = 5, .hh = 5, .r = 3, .e = g2_exponent };
    var area: f32 = 0;
    y = -5;
    while (y < 5) : (y += 0.01) area += 2 * shape.halfWidthAt(y + 0.005) * 0.01;
    try testing.expectApproxEqRel(area, total, 0.02);
}

test "erf is close to the real one, the same many at a time, and 1 from 4 on" {
    const known = [_][2]f32{ .{ 0.1, 0.1124629160 }, .{ 0.5, 0.5204998778 }, .{ 1, 0.8427007929 }, .{ 1.5, 0.9661051465 }, .{ 2, 0.9953222650 }, .{ 3, 0.9999779095 } };
    for (known) |k| {
        try testing.expectApproxEqAbs(k[1], erf(f32, k[0]), 2e-6);
        try testing.expectApproxEqAbs(-k[1], erf(f32, -k[0]), 2e-6);
    }
    // Against its own slope, 2/sqrt(pi) exp(-x²), summed in f64.
    var sum: f64 = 0;
    var before: f32 = 0;
    const step = 1.0 / 4096.0;
    for (0..4 * 4096) |i| {
        const middle = (@as(f64, @floatFromInt(i)) + 0.5) * step;
        sum += std.math.two_sqrtpi * @exp(-middle * middle) * step;
        const x: f32 = @floatCast(middle + step / 2.0);
        const v = erf(f32, x);
        try testing.expectApproxEqAbs(sum, v, 2e-6);
        try testing.expect(v >= before - 2e-6);
        before = v;
        try testing.expectEqual(@as([lanes]f32, @splat(-v)), @as([lanes]f32, erf(Floats, @splat(-x))));
    }
    try testing.expectEqual(0, erf(f32, 0));
    for ([_]f32{ 4, 4.1, 77, 1e30, std.math.inf(f32) }) |x| {
        try testing.expectEqual(1, erf(f32, x));
        try testing.expectEqual(-1, erf(f32, -x));
    }
}

test "a row's pixels lie from the edge as each does alone, at any exponent and far away too" {
    // 2, 4 and 5 are multiplied out; a window's 2^1.25, RyOS's 3.3 and the others go through `power`.
    for ([_]f32{ 2, 2.378, 2.6, 3.3, 4, 5, 20 }) |exponent| {
        for ([_]f32{ 0, 3.25, 10, 24 }) |radius| {
            const shape: Shape = .init(.{ .x0 = 5, .y0 = 7, .x1 = 66, .y1 = 58 }, radius, exponent);
            for ([_]f32{ 0, 1.5, 6 }) |inset| {
                // From a shadow's reach outside the box to its middle.
                var y: f32 = -40.5;
                while (y < 34) : (y += 1) {
                    var x: i32 = -48;
                    while (x < 120) : (x += lanes) {
                        const columns = @as(@Vector(lanes, i32), @splat(x)) + std.simd.iota(i32, lanes);
                        const px = @as(Floats, @floatFromInt(columns)) + every(Floats, 0.5);
                        const row = shape.nearRow(px, y, inset);
                        const covers: [lanes]f32 = row.cover(inset);
                        for (@as([lanes]f32, px), @as([lanes]f32, row.d), covers) |one, d, cover| {
                            const alone = shape.near(one, y, inset);
                            try testing.expectApproxEqAbs(alone.d, d, 1e-4);
                            try testing.expectApproxEqAbs(alone.cover(inset), cover, 1e-4);
                        }
                    }
                }
            }
        }
    }
}

test "boxes off the canvas draw nothing and don't trip" {
    var px: [8 * 8]u32 = undefined;
    var c = testCanvas(&px, 8, 8, .argb8888, .one);
    c.box(.{ .x = 2, .y = 20, .w = 4, .h = 4 }, .{ .radius = 1, .fill = .white });
    c.circle(-30, 2, 2, .white);
    c.box(.{ .x = 12, .y = 12, .w = 4, .h = 4 }, .{ .radius = 1, .fill = .white, .border = .{ .width = 1, .color = .white } });
    c.box(.{ .x = -1e30, .y = 0, .w = 1e30, .h = 4 }, .{ .fill = .white });
    c.box(.{ .x = 0, .y = 0, .w = std.math.nan(f32), .h = 4 }, .{ .fill = .white });
    c.shadow(.{ .x = 100, .y = 100, .w = 4, .h = 4 }, 2, 5, .{ .blur = 4, .color = .black });
    for (px) |v| try testing.expectEqual(@as(u32, 0), v);
}

test "a path fills its triangle and a clipped redraw matches a full one" {
    var full: [24 * 24]u32 = undefined;
    var part: [24 * 24]u32 = undefined;
    const tri = [_][2]f32{ .{ 2, 2 }, .{ 22, 6 }, .{ 6, 22 } };
    const ends = [_]u32{3};
    var a = testCanvas(&full, 24, 24, .argb8888, .one);
    a.path(.{ .x = 0, .y = 0, .w = 24, .h = 24 }, .{ 24, 24 }, &tri, &ends, .white);
    try testing.expectEqual(@as(u32, 0xffffffff), full[8 * 24 + 8]);
    try testing.expectEqual(@as(u32, 0), full[20 * 24 + 20]);
    var b = testCanvas(&part, 24, 24, .argb8888, .one);
    b.path(.{ .x = 0, .y = 0, .w = 24, .h = 24 }, .{ 24, 24 }, &tri, &ends, .white);
    b.clip = .{ .x0 = 7, .y0 = 3, .x1 = 15, .y1 = 18 };
    b.clear(b.clip, .transparent);
    b.path(.{ .x = 0, .y = 0, .w = 24, .h = 24 }, .{ 24, 24 }, &tri, &ends, .white);
    try testing.expectEqualSlices(u32, &full, &part);
}

test "a stroke is solid on its line and empty away from it" {
    var px: [20 * 20]u32 = undefined;
    var c = testCanvas(&px, 20, 20, .xrgb8888, .one);
    const pts = [_][2]f32{ .{ 2, 10 }, .{ 18, 10 } };
    const ends = [_]u32{2};
    c.stroke(.{ .x = 0, .y = 0, .w = 20, .h = 20 }, .{ 20, 20 }, &pts, &ends, false, 2, .white);
    try testing.expectEqual(@as(u32, 0xffffffff), px[10 * 20 + 10]);
    try testing.expectEqual(@as(u32, 0xff000000), px[5 * 20 + 10]);
}

test "lines that cross or meet cover what they cover together" {
    var px: [16 * 16]u32 = undefined;
    const Lines = struct { points: []const [2]f32, ends: []const u32, at: [2]usize, want: f32 };
    for ([_]Lines{
        // Two lines a pixel wide, each half on the four pixels of the middle: three quarters together.
        .{ .points = &.{ .{ 3, 8 }, .{ 13, 8 }, .{ 8, 3 }, .{ 8, 13 } }, .ends = &.{ 2, 4 }, .at = .{ 7, 7 }, .want = 0.75 },
        // A corner, from the inside.
        .{ .points = &.{ .{ 8, 3 }, .{ 8, 8 }, .{ 13, 8 } }, .ends = &.{3}, .at = .{ 8, 7 }, .want = 0.75 },
        // The same line twice is one line.
        .{ .points = &.{ .{ 3, 8 }, .{ 13, 8 }, .{ 12, 8 }, .{ 4, 8 } }, .ends = &.{ 2, 4 }, .at = .{ 7, 7 }, .want = 0.5 },
        .{ .points = &.{ .{ 3, 8 }, .{ 13, 8 }, .{ 3, 8 } }, .ends = &.{3}, .at = .{ 7, 8 }, .want = 0.5 },
        // Two side by side, with nothing between them.
        .{ .points = &.{ .{ 3, 7.5 }, .{ 13, 7.5 }, .{ 3, 8.5 }, .{ 13, 8.5 } }, .ends = &.{ 2, 4 }, .at = .{ 7, 7 }, .want = 1 },
        // Half a pixel to either side of the middle of one: it is full between them.
        .{ .points = &.{ .{ 3, 7 }, .{ 13, 7 }, .{ 3, 8 }, .{ 13, 8 } }, .ends = &.{ 2, 4 }, .at = .{ 7, 7 }, .want = 1 },
    }) |case| {
        var c = testCanvas(&px, 16, 16, .xrgb8888, .one);
        c.tone = .plain;
        c.stroke(.{ .x = 0, .y = 0, .w = 16, .h = 16 }, .{ 16, 16 }, case.points, case.ends, false, 1, .white);
        try testing.expectApproxEqAbs(case.want * 255, @as(f32, @floatFromInt(px[case.at[1] * 16 + case.at[0]] & 0xff)), 1);
    }
}

test "contours that lie over each other are filled once" {
    var px: [16 * 16]u32 = undefined;
    var c = testCanvas(&px, 16, 16, .xrgb8888, .one);
    c.tone = .plain;
    c.path(.{ .x = 0, .y = 0, .w = 16, .h = 16 }, .{ 16, 16 }, &.{
        .{ 3, 7.5 }, .{ 13, 7.5 }, .{ 13, 8.5 }, .{ 3, 8.5 },
        .{ 7.5, 3 }, .{ 8.5, 3 },  .{ 8.5, 13 }, .{ 7.5, 13 },
    }, &.{ 4, 8 }, .white);
    for ([_]usize{ 7 * 16 + 7, 7 * 16 + 8, 8 * 16 + 7, 8 * 16 + 8 }) |i| try testing.expectApproxEqAbs(191, @as(f32, @floatFromInt(px[i] & 0xff)), 1);
}

test "a stroke with points that are no numbers stays in the canvas, however far left its shape begins" {
    // Past 2^24 an f32 rounded the canvas's own columns, and the first came out left of the canvas.
    var a: [40 * 6]u32 = undefined;
    var b: [40 * 6]u32 = undefined;
    const nan = std.math.nan(f32);
    // At the far end: with a point near the canvas it is drawn another way (`farOff`).
    const pts = [_][2]f32{ .{ nan, 2 }, .{ nan, 3 }, .{ 0, nan } };
    const ends = [_]u32{3};
    for (0..64) |i| {
        const far = @as(f32, 1 << 24) * @as(f32, @floatFromInt(1 + i % 5)) + @as(f32, @floatFromInt(i * 2));
        const rect: Rect = .{ .x = -far, .y = 0, .w = 2 * far, .h = 6 };
        var ca = testCanvas(&a, 40, 6, .xrgb8888, .one);
        var cb = testCanvas(&b, 40, 6, .xrgb8888, .one);
        ca.clip = .{ .x0 = @intCast(i % 3), .y0 = 0, .x1 = @intCast(35 + i % 6), .y1 = 6 };
        cb.clip = ca.clip;
        ca.stroke(rect, .{ 40, 6 }, &pts, &ends, i % 2 == 0, 3, .white);
        plainStroke(&cb, rect, .{ 40, 6 }, &pts, &ends, i % 2 == 0, 3, .white);
        try testing.expectEqualSlices(u32, &b, &a);
    }
}

fn plainStroke(c: *Canvas, rect: Rect, view: [2]f32, points: []const [2]f32, ends: []const u32, closed: bool, width: f32, color: Color) void {
    if (!(view[0] > 0 and view[1] > 0) or !(width > 0)) return;
    const half = width * c.scale.factor() / 2;
    const full = rect.cover(c.scale, geom.toInt(@ceil(half)) + 1);
    c.strokePlain(full, mapping(c, rect, view, full), points, ends, closed, half, color);
}

test "a stroke gives the plain stroke's pixels: random icons, scales, clips and NaN points" {
    var rng: std.Random.DefaultPrng = .init(41);
    const r = rng.random();
    const w = 97;
    const h = 83;
    var a: [w * h]u32 = undefined;
    var b: [w * h]u32 = undefined;
    var pts: [300][2]f32 = undefined;
    var ends: [6]u32 = undefined;
    for (0..3000) |round| {
        // A few with more segments than fit beside each other.
        const n_pts = if (round % 200 == 0) 300 else 1 + r.uintLessThan(usize, if (round % 10 == 0) 80 else 16);
        for (pts[0..n_pts]) |*pt| pt.* = .{ r.float(f32) * 30 - 3, r.float(f32) * 30 - 3 };
        if (round % 97 == 0) pts[r.uintLessThan(usize, n_pts)][r.uintLessThan(usize, 2)] = std.math.nan(f32);
        if (round % 89 == 0) pts[r.uintLessThan(usize, n_pts)] = pts[0];
        const n_ends = 1 + r.uintLessThan(usize, ends.len);
        for (ends[0..n_ends]) |*e| e.* = r.uintLessThan(u32, @intCast(n_pts + 2));
        std.mem.sort(u32, ends[0..n_ends], {}, std.sort.asc(u32));
        const scale: Scale = .{ .per120 = 90 + r.uintLessThan(u32, 300) };
        const rect: Rect = .{ .x = r.float(f32) * 20 - 5, .y = r.float(f32) * 20 - 5, .w = 5 + r.float(f32) * 40, .h = 5 + r.float(f32) * 40 };
        const view = [2]f32{ 24, 24 };
        const width = 0.3 + r.float(f32) * 4;
        const closed = r.boolean();
        const color = Color.hexAlpha(r.int(u24), 0.2 + 0.8 * r.float(f32));
        const format: Format = if (r.boolean()) .argb8888 else .xrgb8888;
        for (&a, &b) |*x, *y| {
            x.* = r.int(u32) | 0xff000000;
            y.* = x.*;
        }
        var ca = testCanvas(&a, w, h, format, scale);
        var cb = testCanvas(&b, w, h, format, scale);
        if (r.boolean()) {
            const clip = DeviceRect.sized(r.intRangeLessThan(i32, 0, 50), r.intRangeLessThan(i32, 0, 40), r.intRangeLessThan(i32, 0, 60), r.intRangeLessThan(i32, 0, 50));
            ca.clip = clip;
            cb.clip = clip;
        }
        ca.stroke(rect, view, pts[0..n_pts], ends[0..n_ends], closed, width, color);
        plainStroke(&cb, rect, view, pts[0..n_pts], ends[0..n_ends], closed, width, color);
        try testing.expectEqualSlices(u32, &b, &a);
    }
    // An end far off the canvas: culled, 1e8 came out 6 px short (a review, 2026-12-14).
    for ([_][2][2]f32{ .{ .{ 40.5, 1e8 }, .{ 40.5, 20 } }, .{ .{ 1e8, 40.5 }, .{ 20, 40.5 } }, .{ .{ 2e7, 2e7 }, .{ 30.7, 33.2 } } }) |seg| {
        for (&a, &b) |*x, *y| {
            x.* = r.int(u32) | 0xff000000;
            y.* = x.*;
        }
        var ca = testCanvas(&a, w, h, .argb8888, .one);
        var cb = testCanvas(&b, w, h, .argb8888, .one);
        const rect: Rect = .{ .x = 0, .y = 0, .w = 64, .h = 64 };
        ca.stroke(rect, .{ 64, 64 }, &seg, &.{2}, false, 2, .white);
        plainStroke(&cb, rect, .{ 64, 64 }, &seg, &.{2}, false, 2, .white);
        try testing.expectEqualSlices(u32, &b, &a);
    }
}

test "an image copies at its own size and scales smoothly otherwise" {
    var src: [4 * 4]u32 = @splat(0xff00ff00);
    src[0] = 0xffff0000;
    var px: [8 * 8]u32 = undefined;
    var c = testCanvas(&px, 8, 8, .xrgb8888, .one);
    c.image(.{ .x = 1, .y = 1, .w = 4, .h = 4 }, 0, g2_exponent, .{ .pixels = &src, .width = 4, .height = 4 }, 1);
    try testing.expectEqual(@as(u32, 0xffff0000), px[1 * 8 + 1]);
    try testing.expectEqual(@as(u32, 0xff00ff00), px[4 * 8 + 4]);
    var c2 = testCanvas(&px, 8, 8, .xrgb8888, Scale.whole(2));
    c2.image(.{ .x = 0, .y = 0, .w = 4, .h = 4 }, 0, g2_exponent, .{ .pixels = &src, .width = 4, .height = 4 }, 1);
    try testing.expectEqual(@as(u32, 0xff00ff00), px[7 * 8 + 7]);
}

test "an image's straight copy gives the same pixels as the shaped path, clipped or not" {
    // The copy fast path (radius 0, same size, full strength) against the general path, which a
    // tiny radius forces: opaque, translucent and clear premultiplied pixels, both formats.
    var rng: std.Random.DefaultPrng = .init(7);
    const r = rng.random();
    var src: [16 * 12]u32 = undefined;
    for (&src) |*px| {
        const a: u32 = switch (r.uintLessThan(u8, 3)) {
            0 => 255,
            1 => 0,
            else => r.int(u8),
        };
        const ch = struct {
            fn ch(rand: std.Random, alpha: u32) u32 {
                return rand.uintAtMost(u32, alpha);
            }
        }.ch;
        px.* = a << 24 | ch(r, a) << 16 | ch(r, a) << 8 | ch(r, a);
    }
    inline for (.{ Format.xrgb8888, Format.argb8888 }) |format| {
        for ([_]?DeviceRect{ null, .{ .x0 = 5, .y0 = 4, .x1 = 13, .y1 = 9 } }) |clip| {
            var fast: [20 * 16]u32 = undefined;
            var slow: [20 * 16]u32 = undefined;
            for (&fast, &slow, 0..) |*f, *sl, i| {
                f.* = @as(u32, @truncate(i *% 2654435761)) | 0xff000000;
                sl.* = f.*;
            }
            var a = testCanvas(&fast, 20, 16, format, .one);
            var b = testCanvas(&slow, 20, 16, format, .one);
            if (clip) |cl| {
                a.clip = cl;
                b.clip = cl;
            }
            const img: Image = .{ .pixels = &src, .width = 16, .height = 12 };
            a.image(.{ .x = 2, .y = 3, .w = 16, .h = 12 }, 0, g2_exponent, img, 1);
            b.image(.{ .x = 2, .y = 3, .w = 16, .h = 12 }, 0.0001, g2_exponent, img, 1);
            try testing.expectEqualSlices(u32, &slow, &fast);
        }
    }
}

test "a shape's region follows its corners and keeps the middle whole" {
    var out: [64]DeviceRect = undefined;
    const rows = shapeRegion(.{ .x = 0, .y = 0, .w = 108, .h = 42 }, 9, circle_exponent, &out);
    // Top and bottom mirror each other; the middle is one full-width rectangle.
    try testing.expect(rows.len > 3 and rows.len < 42);
    try testing.expect(rows[0].x0 >= 2);
    var middle = false;
    for (rows) |r| if (r.x0 == 0 and r.x1 == 108) {
        middle = true;
    };
    try testing.expect(middle);
    try testing.expectEqual(rows[0].x0, rows[rows.len - 1].x0);
    // Too few slots: still covers everything.
    const few = shapeRegion(.{ .x = 0, .y = 0, .w = 108, .h = 42 }, 9, circle_exponent, out[0..2]);
    try testing.expectEqual(@as(i32, 42), few[few.len - 1].y1);
}

// ---- the vector paths against the plain ones ----

/// `gradient` with every pixel on its own.
fn gradientPlain(c: *Canvas, g: Gradient) void {
    if (g.stop_count == 0) return;
    const outer = g.rect.snap(c.scale);
    const area = c.bounds(outer);
    if (area.isEmpty()) return;
    const shape = Shape.init(outer, c.scale.px(g.radius), g.exponent);
    const ramp: Ramp = .init(outer, g);
    for (@intCast(area.y0)..@intCast(area.y1)) |y| for (@intCast(area.x0)..@intCast(area.x1)) |x| {
        const cover = shape.near(@as(f32, @floatFromInt(x)) + 0.5, @as(f32, @floatFromInt(y)) + 0.5, 0).cover(0);
        if (cover <= 0) continue;
        const p = ramp.colour(ramp.row(y), x);
        if (p.a != 0) c.blendPart(x, y, p, color_mod.byte(cover));
    };
}

/// `gradient` as it was before the pattern: every colour rounded to the nearest.
fn gradientRounded(c: *Canvas, g: Gradient) void {
    const outer = g.rect.snap(c.scale);
    const area = c.bounds(outer);
    const ramp: Ramp = .init(outer, g);
    for (@intCast(area.y0)..@intCast(area.y1)) |y| for (@intCast(area.x0)..@intCast(area.x1)) |x| {
        var row_ = ramp.row(y);
        row_.bias = &@splat(0.5);
        const p = ramp.colour(row_, x);
        if (p.a != 0) c.blendAt(x, y, p);
    };
}

/// `shadow` as it was before its solid span and vector blend (zui 2347b20).
fn shadowPlain(c: *Canvas, rect: Rect, radius: f32, exponent: f32, sh: Shadow) void {
    const p = sh.color.premultiplied();
    if (p.a == 0 or rect.isEmpty()) return;
    const area = c.bounds(c.shadowBounds(rect, sh));
    if (area.isEmpty()) return;
    const owner = Shape.init(rect.snap(c.scale), c.scale.px(radius), exponent);
    const blurred: Blurred = .of(.of(sh, c.scale), owner, 0);
    if (blurred.hw <= 0 or blurred.hh <= 0) return;
    const x0: usize = @intCast(area.x0);
    const width: usize = @intCast(area.x1 - area.x0);
    for (@intCast(area.y0)..@intCast(area.y1)) |y| {
        const py = @as(f32, @floatFromInt(y)) + 0.5;
        const shade = blurred.row(py);
        if (shade.kind == .none) continue;
        for (x0..x0 + width) |x| {
            const px = @as(f32, @floatFromInt(x)) + 0.5;
            const under = owner.near(px, py, 0).cover(0);
            if (under >= 1) continue;
            const all = blurred.valueIn(f32, &shade, px, py);
            const v = if (shade.kind == .sharp) all - under else all * (1 - under);
            if (v <= 0) continue;
            c.blendAt(x, y, p.scale(color_mod.byte(v)));
        }
    }
}

/// A random case for the comparisons: a scale, a box somewhere in (and partly off) a 72 x 56
/// canvas, its corners, and a clip that is sometimes the whole canvas.
const Case = struct {
    scale: Scale,
    rect: Rect,
    radius: f32,
    exponent: f32,
    clip: ?DeviceRect,
    format: Format,

    fn pick(r: std.Random) Case {
        const scales = [_]u32{ 60, 120, 150, 180, 240, 300 };
        const exponents = [_]f32{ circle_exponent, g2_exponent, 4, 1, 7.5, 20 };
        const radii = [_]f32{ 0, 0.3, 3, 9.5, 1000 };
        return .{
            .scale = .{ .per120 = scales[r.uintLessThan(usize, scales.len)] },
            .rect = .{ .x = r.float(f32) * 30 - 6, .y = r.float(f32) * 24 - 6, .w = r.float(f32) * 50 + 0.5, .h = r.float(f32) * 40 + 0.5 },
            .radius = radii[r.uintLessThan(usize, radii.len)],
            .exponent = exponents[r.uintLessThan(usize, exponents.len)],
            .clip = if (r.boolean()) null else .{ .x0 = r.intRangeLessThan(i32, 0, 30), .y0 = r.intRangeLessThan(i32, 0, 20), .x1 = r.intRangeLessThan(i32, 31, 72), .y1 = r.intRangeLessThan(i32, 21, 56) },
            .format = if (r.boolean()) .argb8888 else .xrgb8888,
        };
    }

    /// Two canvases with the same noisy pixels (alpha bytes too), clipped the same.
    fn canvases(case: Case, r: std.Random, a: []u32, b: []u32) [2]Canvas {
        for (a, b) |*x, *y| {
            x.* = r.int(u32);
            y.* = x.*;
        }
        var ca: Canvas = .init(a, 72, 56, case.format, case.scale);
        var cb: Canvas = .init(b, 72, 56, case.format, case.scale);
        if (case.clip) |clip| {
            ca.clip = clip;
            cb.clip = clip;
        }
        return .{ ca, cb };
    }
};

/// A box's colour at a pixel, of which it covers `cover` (> 0), said another way than `Share` does.
fn colorPlain(fill: Premul, edge: Premul, bw: f32, at: Near, cover: f32) Premul {
    if (!(bw > 0)) return fill;
    const inner = at.cover(bw);
    if (inner <= 0) return edge;
    const share = color_mod.byte(inner / cover);
    return fill.scale(share).plus(edge.scale(255 - share));
}

/// `box` one pixel at a time: every pixel's own distance, every pixel blended alone.
fn boxPlain(c: *Canvas, rect: Rect, style: BoxStyle) void {
    const outer = rect.snap(c.scale);
    const area = c.bounds(outer);
    if (area.isEmpty()) return;
    const shape = Shape.init(outer, c.scale.px(style.radius), style.exponent);
    const bw = @min(c.scale.line(style.border.width), @min(shape.hw, shape.hh));
    const fill = style.fill.premultiplied();
    const inks = style.border.inks(fill, outer.y0, outer.y1);
    if (fill.a == 0 and !(bw > 0 and style.border.shows())) return;
    for (@intCast(area.y0)..@intCast(area.y1)) |y| {
        const edge = if (bw > 0) inks.at(y) else Premul.zero;
        const py = @as(f32, @floatFromInt(y)) + 0.5;
        for (@intCast(area.x0)..@intCast(area.x1)) |x| {
            const px = @as(f32, @floatFromInt(x)) + 0.5;
            const at = shape.near(px, py, bw);
            const cover = at.cover(0);
            if (cover <= 0) continue;
            c.blendPart(x, y, colorPlain(fill, edge, bw, at, cover), color_mod.byte(cover));
        }
    }
}

test "a box's spans paint what painting each pixel alone paints" {
    var prng: std.Random.DefaultPrng = .init(2026_12_11_17);
    const r = prng.random();
    var a: [72 * 56]u32 = undefined;
    var b: [72 * 56]u32 = undefined;
    const colors = [_]Color{ .white, Color.white.withAlpha(0.06), Color.hex(0x3060ff).withAlpha(0.7), .transparent, Color.hex(0xff8000), Color.black.withAlpha(0.004) };
    for (0..2000) |_| {
        const case: Case = .pick(r);
        const style: BoxStyle = .{
            .radius = case.radius,
            .exponent = case.exponent,
            .fill = colors[r.uintLessThan(usize, colors.len)],
            .border = .{ .width = if (r.boolean()) 0 else r.float(f32) * 4, .color = colors[r.uintLessThan(usize, colors.len)], .bottom = if (r.boolean()) null else colors[r.uintLessThan(usize, colors.len)], .over = r.boolean() },
        };
        var c = case.canvases(r, &a, &b);
        boxPlain(&c[0], case.rect, style);
        c[1].box(case.rect, style);
        // The solid middle skips a clear fill (`blendSpan`) where blending it alone set an XRGB
        // pixel's alpha byte, which XRGB doesn't show. Every other byte must match.
        if (case.format == .xrgb8888) for (&a, &b) |*x, *y| {
            x.* &= 0x00ffffff;
            y.* &= 0x00ffffff;
        };
        try testing.expectEqualSlices(u32, &a, &b);
    }
}

test "big circles and round-ended boxes paint what painting each pixel alone paints" {
    // Their rows are all corner: the solid runs inside the curves (2026-12-14) carry most pixels.
    var prng: std.Random.DefaultPrng = .init(2026_12_14);
    const r = prng.random();
    const w = 220;
    const h = 170;
    const a = try testing.allocator.alloc(u32, w * h);
    defer testing.allocator.free(a);
    const b = try testing.allocator.alloc(u32, w * h);
    defer testing.allocator.free(b);
    const exponents = [_]f32{ circle_exponent, 3, 4, g2_exponent, 7.5, 20, 1, 1.3 };
    const scales = [_]u32{ 120, 150, 180, 240 };
    for (0..400) |_| {
        const scale: Scale = .{ .per120 = scales[r.uintLessThan(usize, scales.len)] };
        const side = 4 + r.float(f32) * 80;
        const long = if (r.boolean()) side else side * (1 + r.float(f32) * 0.6);
        const rect: Rect = .{ .x = r.float(f32) * 6 - 2, .y = r.float(f32) * 6 - 2, .w = long, .h = side };
        const style: BoxStyle = .{
            .radius = if (r.uintLessThan(u8, 4) == 0) side * r.float(f32) / 2 else side / 2,
            .exponent = exponents[r.uintLessThan(usize, exponents.len)],
            .fill = Color.hex(0x3060ff).withAlpha(if (r.boolean()) 1 else 0.7),
            .border = .{ .width = if (r.boolean()) 0 else r.float(f32) * 3, .color = .white, .bottom = if (r.boolean()) null else .hexAlpha(0xff8000, 0.3), .over = r.boolean() },
        };
        for (a, b) |*x, *y| {
            x.* = r.int(u32) | 0xff000000;
            y.* = x.*;
        }
        var ca: Canvas = .init(a, w, h, .argb8888, scale);
        var cb: Canvas = .init(b, w, h, .argb8888, scale);
        boxPlain(&ca, rect, style);
        cb.box(rect, style);
        try testing.expectEqualSlices(u32, a, b);
    }
}

test "every pixel of a flat span is between the corners, as distance sees it" {
    var prng: std.Random.DefaultPrng = .init(171211);
    const r = prng.random();
    for (0..4000) |_| {
        const case: Case = .pick(r);
        const outer = case.rect.snap(case.scale);
        const shape = Shape.init(outer, case.scale.px(case.radius), case.exponent);
        const x0: usize = r.uintLessThan(usize, 40);
        const x_end = x0 + r.uintLessThan(usize, 60);
        for (0..60) |y| {
            const py = @as(f32, @floatFromInt(y)) + 0.5;
            const f0, const f1 = shape.flatSpan(py, x0, x_end);
            try testing.expect(f0 <= f1 and f1 <= x_end and (f0 == f1 or f0 >= x0));
            if (f1 <= f0) continue;
            const want = shape.distance(@as(f32, @floatFromInt(f0)) + 0.5, py);
            for (f0..f1) |x| {
                const px = @as(f32, @floatFromInt(x)) + 0.5;
                try testing.expect(shape.straightAt(x));
                try testing.expectEqual(@as(u32, @bitCast(want)), @as(u32, @bitCast(shape.distance(px, py))));
            }
        }
    }
}

test "a gradient is at most one step from the nearest colour, hides its stripes, and keeps whole colours" {
    const w = 64;
    const h = 256;
    var a: [w * h]u32 = undefined;
    var b: [w * h]u32 = undefined;
    // 3 to 5 steps over 256 rows: rounded, a colour is a stripe of dozens of rows.
    for ([_]f32{ 180, 0, 160, 90 }) |angle| {
        var g: Gradient = .{ .rect = .{ .w = w, .h = h }, .angle = angle, .stop_count = 2 };
        g.stops[0] = .{ .at = 0, .color = .hex(0x14161c) };
        g.stops[1] = .{ .at = 1, .color = .hex(0x171a21) };
        var c: Canvas = .init(&a, w, h, .xrgb8888, .one);
        var plain: Canvas = .init(&b, w, h, .xrgb8888, .one);
        c.gradient(g);
        gradientRounded(&plain, g);
        for (a, b) |p, q| inline for (.{ 0, 8, 16 }) |i| {
            try testing.expect(@abs(@as(i32, @intCast(p >> i & 255)) - @as(i32, @intCast(q >> i & 255))) <= 1);
        };
        // What the eye makes of 8 × 8 pixels is the colour between the two that a screen has.
        const ramp: Ramp = .init(.{ .x1 = w, .y1 = h }, g);
        var off: [2]f32 = .{ 0, 0 };
        for (0..h / 8) |by| for (0..w / 8) |bx| {
            const at = (ramp.row(by * 8 + 3).at(bx * 8 + 3) + ramp.row(by * 8 + 4).at(bx * 8 + 4)) / 2;
            const want = ramp.parts[1].from[1] + ramp.parts[1].slope[1] * at;
            for (&off, [_][]const u32{ &a, &b }) |*worst, px| {
                var sum: u32 = 0;
                for (0..64) |i| sum += px[(by * 8 + i / 8) * w + bx * 8 + i % 8] >> 8 & 255;
                worst.* = @max(worst.*, @abs(@as(f32, @floatFromInt(sum)) / 64 - want));
            }
        };
        try testing.expect(off[0] < 0.05 and (angle == 90 or off[1] > 0.4));
    }
    // One colour at both ends is that colour everywhere, see-through too.
    for ([_]Color{ .hex(0x14161c), .hex(0xffffff), .hex(0x010203), Color.hex(0x3060ff).withAlpha(0.5) }) |color| {
        var g: Gradient = .{ .rect = .{ .w = w, .h = h }, .angle = 33, .stop_count = 2 };
        g.stops[0] = .{ .at = 0, .color = color };
        g.stops[1] = .{ .at = 1, .color = color };
        @memset(&a, 0);
        var c: Canvas = .init(&a, w, h, .argb8888, .one);
        c.gradient(g);
        for (a) |px| for ([_]u5{ 0, 8, 16, 24 }) |s| {
            const want = color.premultiplied().pixel();
            try testing.expect(@abs(@as(i32, @intCast(px >> s & 255)) - @as(i32, @intCast(want >> s & 255))) <= @intFromBool(color.a < 1));
        };
    }
}

test "a gradient's vector path paints what painting each pixel alone paints" {
    var prng: std.Random.DefaultPrng = .init(2026_12_11);
    const r = prng.random();
    var a: [72 * 56]u32 = undefined;
    var b: [72 * 56]u32 = undefined;
    const colors = [_]Color{ .white, Color.white.withAlpha(0.06), Color.hex(0x3060ff).withAlpha(0.7), .transparent, Color.hex(0xff8000), .{ .r = 1, .g = 0.5, .b = 0, .a = std.math.nan(f32) } };
    for (0..600) |_| {
        const case: Case = .pick(r);
        var g: Gradient = .{ .rect = case.rect, .radius = case.radius, .exponent = case.exponent, .angle = r.float(f32) * 720 - 360 };
        g.stop_count = r.intRangeAtMost(u8, 1, max_stops);
        // Stops in order, out of order, and on top of each other (a zero-length segment).
        var at: f32 = r.float(f32) * 0.3 - 0.1;
        for (g.stops[0..g.stop_count]) |*stop| {
            stop.* = .{ .at = at, .color = colors[r.uintLessThan(usize, colors.len)] };
            at += switch (r.uintLessThan(u8, 4)) {
                0 => 0,
                1 => -0.2,
                else => r.float(f32) * 0.6,
            };
        }
        var c = case.canvases(r, &a, &b);
        gradientPlain(&c[0], g);
        c[1].gradient(g);
        try testing.expectEqualSlices(u32, &a, &b);
    }
}

test "a shadow's solid span and vector blend paint what painting each pixel alone paints" {
    var prng: std.Random.DefaultPrng = .init(1211);
    const r = prng.random();
    var a: [72 * 56]u32 = undefined;
    var b: [72 * 56]u32 = undefined;
    for (0..600) |_| {
        const case: Case = .pick(r);
        const blurs = [_]f32{ 0, 0.1, 2, 8, 24 };
        const sh: Shadow = .{
            .dx = r.float(f32) * 8 - 4,
            .dy = r.float(f32) * 10 - 2,
            .blur = blurs[r.uintLessThan(usize, blurs.len)],
            .spread = r.float(f32) * 6 - 3,
            .color = Color.black.withAlpha(r.float(f32)),
        };
        var c = case.canvases(r, &a, &b);
        shadowPlain(&c[0], case.rect, case.radius, case.exponent, sh);
        c[1].shadow(case.rect, case.radius, case.exponent, sh);
        // The plain version blended a zero colour where the share rounds to 0, setting an XRGB
        // pixel's alpha byte, which XRGB doesn't show. Every other byte must match.
        if (case.format == .xrgb8888) for (&a, &b) |*x, *y| {
            x.* &= 0x00ffffff;
            y.* &= 0x00ffffff;
        };
        try testing.expectEqualSlices(u32, &a, &b);
    }
}

test "coverRow draws what blending each pixel alone draws" {
    const n = 3 * lanes + 1;
    // Around the rounding edges of a byte, and the odd ones: NaN, infinities, below zero.
    const specials = [_]f32{ 0, -0.0, -1, 1e-9, 0.5 / 255.0, 0.5 / 255.0 + 1e-7, 1.5 / 255.0, 0.5, 254.5 / 255.0, 0.999, 1, 1.5, std.math.inf(f32), -std.math.inf(f32), std.math.nan(f32) };
    var prng: std.Random.DefaultPrng = .init(7);
    const r = prng.random();
    for ([_]Format{ .argb8888, .xrgb8888 }) |format| for (0..2000) |round| {
        const color: Premul = .fromPixel(r.int(u32));
        var values: [n]f32 = undefined;
        for (&values) |*v| v.* = if (r.boolean()) specials[r.uintLessThan(usize, specials.len)] else r.float(f32) * 1.2 - 0.1;
        // Whole steps with nothing to draw, so the skip is taken too.
        if (round % 4 == 0) @memset(values[0..lanes], 0);
        var want: [n]u32 = undefined;
        for (&want) |*w| w.* = r.int(u32);
        var got = want;
        for (&want, values) |*w, v| {
            if (color_mod.byte(v) > 0) w.* = over(format, w.*, color.scale(color_mod.byte(v)));
        }
        coverRow(format, &got, &values, color);
        try testing.expectEqualSlices(u32, &want, &got);
    };
}

test "every pixel of a solid span is fully inside its shape" {
    var prng: std.Random.DefaultPrng = .init(99);
    const r = prng.random();
    for (0..3000) |_| {
        const d: DeviceRect = .{ .x0 = r.intRangeLessThan(i32, -5, 20), .y0 = r.intRangeLessThan(i32, -5, 20), .x1 = r.intRangeLessThan(i32, 21, 90), .y1 = r.intRangeLessThan(i32, 21, 70) };
        const shape: Shape = .init(d, r.float(f32) * 30, 1 + r.float(f32) * 10);
        const inset = r.float(f32) * 4;
        var y: i32 = -6;
        while (y < 72) : (y += 1) {
            const py = @as(f32, @floatFromInt(y)) + 0.5;
            const x0 = r.uintLessThan(usize, 10);
            const lo, const hi = shape.solidSpan(py, inset, x0, 80);
            try testing.expect(lo >= x0 and lo <= hi and hi <= 80);
            for (lo..hi) |x| {
                const px = @as(f32, @floatFromInt(x)) + 0.5;
                // Full coverage, and with an `inset` past the box's border too.
                try testing.expectEqual(@as(u8, 255), color_mod.byte(shape.near(px, py, inset).cover(inset)));
            }
        }
    }
}

test "a corner row's solid run passes pixel by pixel at every exponent and depth" {
    // The cases the run's reasoning is weakest at: exponents under 2 and at 20 (whose estimate
    // has bumps deep inside), depths up to the radius, big radii and clips cutting a run.
    var prng: std.Random.DefaultPrng = .init(2026_12_14_2);
    const r = prng.random();
    const exponents = [_]f32{ 1, 1.15, 1.4, 1.9, circle_exponent, 3, g2_exponent, 11, 20 };
    var taken: usize = 0;
    for (0..1500) |_| {
        const side = r.intRangeLessThan(i32, 4, 300);
        const long = side + r.intRangeLessThan(i32, 0, 40);
        const left = r.intRangeLessThan(i32, -20, 20);
        const shape: Shape = .init(.{ .x0 = left, .y0 = 0, .x1 = left + long, .y1 = side }, @as(f32, @floatFromInt(side)) * (0.25 + r.float(f32) / 4), exponents[r.uintLessThan(usize, exponents.len)]);
        const deepest = [_]f32{ 0.1, 0.55, 1 };
        const inset = r.float(f32) * shape.r * deepest[r.uintLessThan(usize, deepest.len)];
        const x0 = r.uintLessThan(usize, 30);
        const x_end: usize = @intCast(@max(left + long + 2 - r.intRangeLessThan(i32, 0, 30), 1));
        var y: i32 = 0;
        while (y < side) : (y += 1) {
            const py = @as(f32, @floatFromInt(y)) + 0.5;
            const lo, const hi = shape.solidSpan(py, inset, x0, @max(x_end, x0));
            try testing.expect(lo >= x0 and lo <= hi);
            taken += hi - lo;
            for (lo..hi) |x| try testing.expect(shape.distance(@as(f32, @floatFromInt(x)) + 0.5, py) <= -(inset + 0.5));
        }
    }
    try testing.expect(taken > 0);
}

test "a circle row's covered run holds every pixel with any coverage" {
    // Whole and half pixel edges, radii up to half the side and past it, clips cutting the run
    // or missing the box: outside the run, every pixel's own coverage must be 0.
    var prng: std.Random.DefaultPrng = .init(2026_12_14_3);
    const r = prng.random();
    var cut: usize = 0;
    for (0..3000) |_| {
        const side = r.intRangeLessThan(i32, 1, 400);
        const long = side + if (r.boolean()) 0 else r.intRangeLessThan(i32, 0, 60);
        const left = r.intRangeLessThan(i32, -30, 30);
        const radius = if (r.uintLessThan(u8, 3) == 0) r.float(f32) * @as(f32, @floatFromInt(side)) else @as(f32, @floatFromInt(side)) / 2;
        const shape: Shape = .init(.{ .x0 = left, .y0 = 0, .x1 = left + long, .y1 = side }, radius, circle_exponent);
        const x0 = r.uintLessThan(usize, 40);
        const x_end = x0 + r.uintLessThan(usize, @intCast(long + 40));
        var y: i32 = 0;
        while (y < side) : (y += 1) {
            const py = @as(f32, @floatFromInt(y)) + 0.5;
            const lo, const hi = shape.coverSpan(py, x0, x_end);
            try testing.expect(x0 <= lo and lo <= hi and hi <= x_end);
            cut += (lo - x0) + (x_end - hi);
            for (x0..lo) |x| try testing.expectEqual(0, shape.near(@as(f32, @floatFromInt(x)) + 0.5, py, 0).cover(0));
            for (hi..x_end) |x| try testing.expectEqual(0, shape.near(@as(f32, @floatFromInt(x)) + 0.5, py, 0).cover(0));
        }
    }
    try testing.expect(cut > 0);
    // Not a circle: nothing is cut.
    const g2: Shape = .init(.{ .x0 = 0, .y0 = 0, .x1 = 40, .y1 = 40 }, 20, g2_exponent);
    try testing.expectEqual([2]usize{ 0, 40 }, g2.coverSpan(0.5, 0, 40));
}

test "a pixel a whole pixel clear of a box's rectangle has none of the box, whatever its corners" {
    // The case that found the overflow: exponent 20, 47 pixels from a 4.5 pixel corner.
    const found: Shape = .init(.{ .x0 = 29, .y0 = 7, .x1 = 38, .y1 = 77 }, 4.5, 20);
    try testing.expect(found.distance(80.5, 0.5) > 40);
    var prng: std.Random.DefaultPrng = .init(5);
    const r = prng.random();
    for (0..800) |_| {
        const d: DeviceRect = .{ .x0 = r.intRangeLessThan(i32, 0, 30), .y0 = r.intRangeLessThan(i32, 0, 30), .x1 = r.intRangeLessThan(i32, 31, 80), .y1 = r.intRangeLessThan(i32, 31, 80) };
        // Every exponent zui allows, 1 (where the distance is shortest) included.
        // The ends of the range a third of the time each: 1, and 20 (whose powers overflow f32).
        const e = switch (r.uintLessThan(u8, 3)) {
            0 => exponent_range[0],
            1 => exponent_range[1],
            else => exponent_range[0] + r.float(f32) * (exponent_range[1] - exponent_range[0]),
        };
        const shape: Shape = .init(d, r.float(f32) * 40, e);
        for (0..110) |y| for (0..110) |x| {
            const px = @as(f32, @floatFromInt(x)) + 0.5;
            const py = @as(f32, @floatFromInt(y)) + 0.5;
            if (@abs(px - shape.cx) < shape.hw + 1 and @abs(py - shape.cy) < shape.hh + 1) continue;
            try testing.expectEqual(@as(f32, 0), shape.near(px, py, 0).cover(0));
        };
    }
}

test "a gradient's one-colour rows paint what painting each pixel alone paints" {
    // Nearly vertical gradients over wide rows, as a list's fade at its edge: each row is one
    // colour, or two where a rounding step falls inside it.
    var prng: std.Random.DefaultPrng = .init(2026_12_14);
    const r = prng.random();
    const w = 400;
    const h = 90;
    var a: [w * h]u32 = undefined;
    var b: [w * h]u32 = undefined;
    for (0..400) |round| {
        const base: f32 = if (r.boolean()) 180 else 0;
        const angle = base + switch (r.uintLessThan(u8, 4)) {
            0 => 0,
            1 => (r.float(f32) - 0.5) * 0.02,
            2 => (r.float(f32) - 0.5) * 2,
            else => (r.float(f32) - 0.5) * 1e-4,
        };
        var g: Gradient = .{ .rect = .{ .x = r.float(f32) * 6, .y = r.float(f32) * 6 - 3, .w = 300 + r.float(f32) * 90, .h = 20 + r.float(f32) * 70 }, .angle = angle, .radius = if (round % 3 == 0) r.float(f32) * 12 else 0 };
        g.stop_count = r.intRangeAtMost(u8, 2, max_stops);
        var at: f32 = r.float(f32) * 0.2 - 0.05;
        for (g.stops[0..g.stop_count]) |*stop| {
            stop.* = .{ .at = at, .color = Color.hexAlpha(r.int(u24), if (r.boolean()) 1 else r.float(f32)) };
            at += if (r.uintLessThan(u8, 6) == 0) 0 else r.float(f32) * 0.6;
        }
        const scale: Scale = .{ .per120 = 120 + r.uintLessThan(u32, 3) * 60 };
        for ([_]Format{ .argb8888, .xrgb8888 }) |format| {
            var c = Canvas.init(&a, w, h, format, scale);
            if (r.boolean()) c.clip = DeviceRect.sized(r.intRangeLessThan(i32, 0, 40), r.intRangeLessThan(i32, 0, 20), r.intRangeLessThan(i32, 100, 360), r.intRangeLessThan(i32, 10, 70));
            var fast = c;
            fast.pixels = &b;
            for (&a) |*px| px.* = r.int(u32) | if (format == .xrgb8888) @as(u32, 0xff000000) else 0;
            // Premultiplied on ARGB: no channel above alpha.
            if (format == .argb8888) for (&a) |*px| {
                const al = px.* >> 24;
                const rr = @min((px.* >> 16) & 0xff, al);
                const gg = @min((px.* >> 8) & 0xff, al);
                const bb = @min(px.* & 0xff, al);
                px.* = al << 24 | rr << 16 | gg << 8 | bb;
            };
            b = a;
            gradientPlain(&c, g);
            fast.gradient(g);
            try testing.expectEqualSlices(u32, &a, &b);
        }
    }
}

test "gradient runs match the scalar painter in both directions and through clips" {
    const w = 320;
    const h = 68;
    var a: [w * h]u32 = undefined;
    var b: [w * h]u32 = undefined;
    const angles = [_]f32{ 0, 90, -90, 180, 134, -134, 160, 270, 0.00001, 359.99997 };
    for (angles) |angle| {
        for ([_]Format{ .argb8888, .xrgb8888 }) |format| {
            var c = Canvas.init(&a, w, h, format, .one);
            c.clip = .{ .x0 = 11, .y0 = 1, .x1 = 305, .y1 = 65 };
            var fast = c;
            fast.pixels = &b;
            var g: Gradient = .{ .rect = .{ .x = 4, .y = 0, .w = 305, .h = 68 }, .angle = angle, .radius = 11, .stop_count = 3 };
            g.stops[0] = .{ .at = 0, .color = Color.white.withAlpha(0.06) };
            g.stops[1] = .{ .at = 0.4, .color = Color.white.withAlpha(0.015) };
            g.stops[2] = .{ .at = 0.65, .color = .transparent };
            for (0..3) |variant| {
                if (variant == 1) {
                    g.radius = 0;
                    g.stop_count = 2;
                    g.stops[0] = .{ .at = 0, .color = .hex(0x19243b) };
                    g.stops[1] = .{ .at = 1, .color = .hex(0x161831) };
                }
                if (variant == 2) {
                    g.stop_count = 4;
                    g.stops[0].at = 0.05;
                    g.stops[1].at = 0.5;
                    g.stops[2] = .{ .at = 0.50000006, .color = .hex(0x172336) };
                    g.stops[3] = .{ .at = 0.76, .color = .hex(0x1b2336) };
                }
                @memset(&a, 0xaf4a4943);
                b = a;
                gradientPlain(&c, g);
                fast.gradient(g);
                try testing.expectEqualSlices(u32, &a, &b);
            }
        }
    }
}

test "shadow tiles repeat flat rows and columns and keep the fractional offset" {
    const w = 288;
    const h = 148;
    const cache = try testing.allocator.create(PaintCache);
    defer testing.allocator.destroy(cache);
    cache.* = .{};
    var a: [w * h]u32 = undefined;
    var b: [w * h]u32 = undefined;
    for ([_]Format{ .argb8888, .xrgb8888 }) |format| {
        var plain = Canvas.init(&a, w, h, format, .{ .per120 = 180 });
        var fast = plain;
        fast.pixels = &b;
        fast.cache = cache;
        for ([_]f32{ 0, 2, 2.5, -8, 2.5, 0 }, 0..) |x, i| {
            const rect: Rect = .{ .x = x, .y = 11, .w = 160, .h = 69 };
            const sh: Shadow = .{ .blur = 8, .dx = -0.5, .dy = 1.5, .spread = 0.5, .color = if (i % 2 == 0) .hexAlpha(0x79514b, 0.65) else .black };
            @memset(&a, 0xff7d5286);
            b = a;
            fast.clip = if (i == 4) .{ .x0 = 30, .y0 = 0, .x1 = 277, .y1 = 123 } else fast.whole();
            plain.clip = fast.clip;
            shadowPlain(&plain, rect, 8, 5, sh);
            fast.shadow(rect, 8, 5, sh);
            try testing.expectEqualSlices(u32, &a, &b);
            if (i == 0 and format == .argb8888) {
                try testing.expect(cache.shadows.tiles[0].key != null);
                try testing.expect(cache.shadows.tiles[0].x.stride < cache.shadows.tiles[0].key.?.w);
                try testing.expect(cache.shadows.tiles[0].y.stride < cache.shadows.tiles[0].key.?.h);
            }
            if (i == 1 and format == .argb8888) {
                // Two pixels further along is the same mask.
                var kept: usize = 0;
                for (&cache.shadows.tiles) |*tile| kept += @intFromBool(tile.key != null);
                try testing.expectEqual(1, kept);
            }
        }
    }
}

test "a row of a box's edge is what each of its pixels is on its own" {
    var prng: std.Random.DefaultPrng = .init(0x5a17);
    const r = prng.random();
    var row: [70]Share = undefined;
    var partly: usize = 0;
    for (0..4000) |i| {
        const between = r.boolean();
        const w = if (between) 4 + r.float(f32) * 90 else @as(f32, @floatFromInt(r.intRangeAtMost(u32, 4, 90)));
        const h = if (between) 4 + r.float(f32) * 60 else @as(f32, @floatFromInt(r.intRangeAtMost(u32, 4, 60)));
        const x0 = if (between) r.float(f32) * 20 else @as(f32, @floatFromInt(r.uintLessThan(u32, 20)));
        const radius = switch (r.uintLessThan(u32, 5)) {
            0 => 0,
            1 => @min(w, h) / 2,
            2 => 1.0 / 64.0,
            else => r.float(f32) * @min(w, h) / 2,
        };
        const s: Shape = .{
            .cx = x0 + w / 2,
            .cy = h / 2,
            .hw = w / 2,
            .hh = h / 2,
            .r = radius,
            .e = ([_]f32{ 1, 2, 2.3784142, 4, 5, 20 })[i % 6],
        };
        const border = ([_]f32{ 0, 1, 1.25, 2, 7 })[r.uintLessThan(u32, 5)];
        const n = 1 + r.uintLessThan(usize, row.len);
        // Now and then far off, where the powers leave f32's range.
        const from: i32 = if (i % 40 == 0) -(1 << 21) else @as(i32, r.uintLessThan(u8, 40)) - 10;
        const py = r.float(f32) * (h + 4) - 2;
        s.shares(from, py, border, row[0..n]);
        for (row[0..n], 0..) |got, k| {
            const want: Share = .of(s.near(@as(f32, @floatFromInt(from + @as(i32, @intCast(k)))) + 0.5, py, border), border);
            try testing.expectEqual(want, got);
            if (want.cover > 0 and want.cover < 255) partly += 1;
        }
    }
    try testing.expect(partly > 5000);
}

test "any power is right to a few millionths, one at a time and many at once" {
    var worst: f64 = 0;
    for ([_]f32{ 1, 1.3, 2.3784, 3.3, 7.5, 20, 1.0 / 1.3, 1.0 / 2.3784, 1.0 / 3.3, 1.0 / 20.0 }) |e| {
        var x: f32 = 1e-3;
        while (x < 60) : (x *= 1.0031) {
            const want = std.math.pow(f64, x, e);
            const got = power(f32, x, e);
            const many: [lanes]f32 = power(Floats, @splat(x), e);
            try testing.expectEqual(got, many[lanes - 1]);
            // Of what a corner sums up, what is far below 1 doesn't count.
            worst = @max(worst, @abs(got - want) / @max(want, 1e-3));
        }
        try testing.expectApproxEqAbs(1, power(f32, 1, e), 1e-7);
        for ([_]f32{ 0, -0.0, std.math.floatTrueMin(f32), std.math.inf(f32) }) |far| {
            const v = powE(f32, far, e);
            try testing.expect(v >= 0 and !std.math.isInf(v));
        }
    }
    errdefer std.debug.print("off by {d}\n", .{worst});
    try testing.expect(worst < 2e-5);
}

test "the fifth root is right to f32's last places" {
    var worst: f64 = 0;
    var x: f32 = 1e-30;
    while (x < 1e36) : (x *= 1.0173) {
        const want = std.math.pow(f64, x, 0.2);
        worst = @max(worst, @abs(fifthRoot(f32, x) - want) / want);
        const many: [lanes]f32 = fifthRoot(Floats, @splat(x));
        try testing.expectEqual(fifthRoot(f32, x), many[0]);
    }
    try testing.expect(worst < 1.3e-7);
    try testing.expectEqual(1, fifthRoot(f32, 1));
    try testing.expect(fifthRoot(f32, 0) < 1e-7);
    try testing.expect(fifthRoot(f32, std.math.inf(f32)) > 1e7);
}

test "kept corners are what working out each pixel gives, for any radius, curve, border and clip" {
    const w = 91;
    const h = 83;
    var a: [w * h]u32 = undefined;
    var b: [w * h]u32 = undefined;
    const cache = try testing.allocator.create(PaintCache);
    defer testing.allocator.destroy(cache);
    cache.* = .{};
    var seen: usize = 0;
    for ([_]u32{ 120, 132, 150, 160, 210 }) |per| {
        var plain = Canvas.init(&a, w, h, .argb8888, .{ .per120 = per });
        var fast = Canvas.init(&b, w, h, .argb8888, plain.scale);
        fast.cache = cache;
        const s = plain.scale.factor();
        for ([_]f32{ 5, 2, 2.3784, 4, 1.3 }) |e| for (0..68) |step| for ([_]f32{ 0, 1, 2 }) |line| {
            const radius = @as(f32, @floatFromInt(step)) / 2 / s + 0.07;
            const rect: Rect = .{ .x = 1.1 / s, .y = 2.2 / s, .w = (w - 5) / s, .h = (h - 6 - @as(f32, @floatFromInt(step % 2))) / s };
            const style: BoxStyle = .{ .radius = radius, .exponent = e, .fill = .hexAlpha(0xff8844, 0.75), .border = .{ .width = line, .color = .white, .bottom = if (step % 5 == 0) .hexAlpha(0x2040ff, 0.5) else null } };
            for ([_]?DeviceRect{ null, .{ .x0 = 3, .y0 = 3, .x1 = 24, .y1 = 19 } }) |clip| {
                plain.clip = clip orelse plain.whole();
                fast.clip = plain.clip;
                @memset(&a, 0x40102030);
                b = a;
                boxPlain(&plain, rect, style);
                fast.box(rect, style);
                try testing.expectEqualSlices(u32, &a, &b);
            }
            const outer = rect.snap(plain.scale);
            const key = Corners.keyOf(.init(outer, plain.scale.px(radius), e), outer, plain.scale.line(line)) orelse continue;
            // Kept, and one of as many as there is room for.
            try testing.expect(cache.corners.find(key) != null);
            seen += 1;
        };
    }
    try testing.expect(seen > 4000 and std.mem.count(u64, &cache.corners.keys, &.{0}) == 0);
}

test "a busy or disabled paint cache falls back without changing pixels" {
    const cache = try testing.allocator.create(PaintCache);
    defer testing.allocator.destroy(cache);
    cache.* = .{};
    var want: [96 * 64]u32 = undefined;
    var pixels: [96 * 64]u32 = undefined;
    const rect: Rect = .{ .x = 10, .y = 12, .w = 76, .h = 40 };
    var c = Canvas.init(&pixels, 96, 64, .argb8888, .one);
    for (0..3) |i| {
        c.cache = if (i == 1) null else cache;
        if (i == 2) try testing.expect(cache.busy.tryLock());
        defer if (i == 2) cache.busy.unlock();
        c.clear(c.whole(), .transparent);
        c.shadow(rect, 8, 5, .{ .blur = 6, .dy = 2, .color = .hexAlpha(0x546708, 0.4) });
        c.box(rect, .{ .radius = 8, .fill = .hexAlpha(0x9988ff, 0.87) });
        if (i == 0) want = pixels else try testing.expectEqualSlices(u32, &want, &pixels);
    }
}

/// `image` as it was before it painted many pixels at a time (zui ef54c85).
fn imagePlain(c: *Canvas, rect: Rect, radius: f32, exponent: f32, img: Image, opacity: f32) void {
    const stride: usize = if (img.stride == 0) img.width else img.stride;
    const dest = img.place(rect, c.scale);
    const area = c.bounds(dest);
    if (area.isEmpty()) return;
    const shape = Shape.init(dest, c.scale.px(radius), exponent);
    const fade = color_mod.byte(opacity);
    const same = dest.width() == img.width and dest.height() == img.height;
    const rx = @as(f32, @floatFromInt(img.width)) / @as(f32, @floatFromInt(dest.width()));
    const ry = @as(f32, @floatFromInt(img.height)) / @as(f32, @floatFromInt(dest.height()));
    const shrunk = dest.width() < img.width or dest.height() < img.height;
    const ink = img.inkOf();
    for (@intCast(area.y0)..@intCast(area.y1)) |y| for (@intCast(area.x0)..@intCast(area.x1)) |x| {
        const cover = shape.near(@as(f32, @floatFromInt(x)) + 0.5, @as(f32, @floatFromInt(y)) + 0.5, 0).cover(0);
        if (cover <= 0) continue;
        if (shrunk) {
            const own = Premul.fromPixel(meanPlain(img, stride, dest, x, y));
            const mean = (if (ink) |v| v.scale(own.a) else own).scale(fade);
            if (mean.pixel() != 0) c.blendPart(x, y, mean, color_mod.byte(cover));
            continue;
        }
        const lx: usize = @intCast(@as(i32, @intCast(x)) - dest.x0);
        const ly: usize = @intCast(@as(i32, @intCast(y)) - dest.y0);
        var src: Premul = if (same) .fromPixel(img.pixels[ly * stride + lx]) else blk: {
            const fx = std.math.clamp((@as(f32, @floatFromInt(lx)) + 0.5) * rx - 0.5, 0, @as(f32, @floatFromInt(img.width - 1)));
            const fy = std.math.clamp((@as(f32, @floatFromInt(ly)) + 0.5) * ry - 0.5, 0, @as(f32, @floatFromInt(img.height - 1)));
            break :blk bilinear(img.pixels, stride, img.width, img.height, fx, fy);
        };
        if (ink) |v| src = v.scale(src.a);
        if (fade < 255) src = src.scale(fade);
        if (src.pixel() != 0) c.blendPart(x, y, src, color_mod.byte(cover));
    };
}

test "a picture paints what painting each pixel alone paints: scaled, faded, see-through, in one colour, round and cut" {
    const w = 330;
    const h = 90;
    var prng: std.Random.DefaultPrng = .init(2026_12_22);
    const rng = prng.random();
    var a: [w * h]u32 = undefined;
    var b: [w * h]u32 = undefined;
    var px: [70 * 40]u32 = undefined;
    for (0..400) |i| {
        for (&px) |*p| {
            // Clear, solid and valid see-through pixels; now and then one that isn't premultiplied.
            const al = rng.int(u8);
            const v = rng.int(u8);
            p.* = switch (rng.int(u3)) {
                0 => 0,
                1, 2 => 0xff000000 | rng.int(u32),
                3 => rng.int(u32),
                else => (Premul{ .a = al, .r = color_mod.mul255(v, al), .g = color_mod.mul255(v / 2, al), .b = al }).pixel(),
            };
        }
        const ink: ?Color = if (i % 11 < 4) .hexAlpha(rng.int(u24), rng.float(f32)) else null;
        const img: Image = .{ .pixels = &px, .width = rng.intRangeAtMost(u32, 1, 70), .height = rng.intRangeAtMost(u32, 1, 40), .stride = 70, .ink = ink };
        var plain = Canvas.init(&a, w, h, if (i % 2 == 0) .argb8888 else .xrgb8888, .{ .per120 = if (i % 5 == 0) 150 else 120 });
        for (&a) |*p| p.* = rng.int(u32);
        b = a;
        if (i % 3 == 0) plain.clip = .sized(rng.intRangeAtMost(i32, 0, 60), rng.intRangeAtMost(i32, 0, 30), rng.intRangeAtMost(i32, 1, 280), rng.intRangeAtMost(i32, 1, 60));
        var fast = plain;
        fast.pixels = &b;
        const s = plain.scale.factor();
        const rect: Rect = .{
            .x = rng.float(f32) * 60 - 20,
            .y = rng.float(f32) * 40 - 15,
            // A third at the picture's own size.
            .w = if (i % 3 == 1) @as(f32, @floatFromInt(img.width)) / s else 1 + rng.float(f32) * 320,
            .h = if (i % 3 == 1) @as(f32, @floatFromInt(img.height)) / s else 1 + rng.float(f32) * 90,
        };
        const radius: f32 = if (i % 4 == 0) 0 else rng.float(f32) * 20;
        const opacity: f32 = if (i % 7 < 4) 1 else 0.02 + rng.float(f32) * 0.97;
        const exponent = 2 + rng.float(f32) * 4;
        imagePlain(&plain, rect, radius, exponent, img, opacity);
        fast.image(rect, radius, exponent, img, opacity);
        // A mean is added up in another order here, so it may round the other way.
        for (std.mem.asBytes(&a), std.mem.asBytes(&b)) |want, got| try testing.expect(@max(want, got) - @min(want, got) <= 1);
        const dest = rect.snap(plain.scale);
        if (dest.width() >= img.width and dest.height() >= img.height) try testing.expect(std.mem.eql(u32, &a, &b));
    }
}

/// What a pixel of a picture made smaller is: the mean of what it covers, one pixel of the picture after the other.
fn meanPlain(img: Image, stride: usize, dest: DeviceRect, x: usize, y: usize) u32 {
    const share = struct {
        /// How much of pixel `at`'s length pixel `i` of `n` takes, of `of`.
        fn f(i: usize, n: u32, of: u32, at: usize) f64 {
            const ratio = @as(f64, @floatFromInt(of)) / @as(f64, @floatFromInt(n));
            const p: f64 = @floatFromInt(at);
            const from = @as(f64, @floatFromInt(i)) * ratio;
            if (of >= n) return @max(0, @min(from + ratio, p + 1) - @max(from, p)) / ratio;
            const middle = std.math.clamp(from + ratio / 2 - 0.5, 0, @as(f64, @floatFromInt(of - 1)));
            return @max(0, 1 - @abs(middle - p));
        }
    }.f;
    const lx: usize = @intCast(@as(i32, @intCast(x)) - dest.x0);
    const ly: usize = @intCast(@as(i32, @intCast(y)) - dest.y0);
    var sums: [4]f64 = @splat(0);
    for (0..img.height) |py| {
        const down = share(ly, dest.height(), img.height, py);
        if (down == 0) continue;
        for (0..img.width) |px| {
            const part = down * share(lx, dest.width(), img.width, px);
            const bytes: [4]u8 = @bitCast(img.pixels[py * stride + px]);
            for (&sums, bytes) |*s, v| s.* += part * @as(f64, @floatFromInt(v));
        }
    }
    var out: [4]u8 = undefined;
    for (&out, sums) |*o, s| o.* = @intFromFloat(@min(255, @round(s)));
    return @bitCast(out);
}

/// The light that the number `v` gives off, 0 to 1.
fn lightOf(v: f64) f64 {
    const x = v / 255;
    return if (x <= 0.04045) x / 12.92 else std.math.pow(f64, (x + 0.055) / 1.055, 2.4);
}

/// What `inkStep` should come to: the light of ink and ground mixed, worked out exactly.
fn lightMix(ground: u8, ink: u8, a: f64) f64 {
    const y = lightOf(@floatFromInt(ground)) + (lightOf(@floatFromInt(ink)) - lightOf(@floatFromInt(ground))) * a;
    return 255 * (if (y <= 0.0031308) y * 12.92 else 1.055 * std.math.pow(f64, y, 1.0 / 2.4) - 0.055);
}

test "ink at full tone mixes light, plain ink mixes numbers, and both ends are exact" {
    const Pair = struct { ground: u24, ink: u24 };
    for ([_]Pair{
        .{ .ground = 0x101116, .ink = 0xf4f5fb }, .{ .ground = 0x1a1b22, .ink = 0x9a9cab }, .{ .ground = 0xffffff, .ink = 0x101116 },
        .{ .ground = 0xf6f6f9, .ink = 0x5d606e }, .{ .ground = 0x3b6cff, .ink = 0xffffff }, .{ .ground = 0x000000, .ink = 0xffffff },
        .{ .ground = 0xffffff, .ink = 0x000000 }, .{ .ground = 0x808080, .ink = 0x808080 },
    }) |pair| {
        const under = Color.hex(pair.ground).premultiplied();
        const color = Color.hex(pair.ink).premultiplied();
        var before: [3]f64 = @splat(-1);
        var weight: f64 = 0;
        var exact: f64 = 0;
        for (0..256) |a| {
            const cov = [1]u8{@intCast(a)};
            var full = [1]u32{under.pixel()};
            inkRow(.xrgb8888, &full, &cov, &.init(color, .{ .light = 1, .dark = 1 }));
            var plain = [1]u32{under.pixel()};
            inkRow(.xrgb8888, &plain, &cov, &.init(color, .plain));
            const got = Premul.fromPixel(full[0]);
            const flat = Premul.fromPixel(plain[0]);
            const part = @as(f64, @floatFromInt(a)) / 255;
            for ([_]u8{ got.r, got.g, got.b }, [_]u8{ flat.r, flat.g, flat.b }, [_]u8{ under.r, under.g, under.b }, [_]u8{ color.r, color.g, color.b }, &before) |g, f, d, s, *b| {
                // A pixel may be off by a fifth of the way between the two colours; all of them together, which
                // is how heavy a stroke looks, by a thirtieth.
                const way = @abs(@as(f64, @floatFromInt(s)) - @as(f64, @floatFromInt(d)));
                try testing.expectApproxEqAbs(lightMix(d, s, part), @as(f64, @floatFromInt(g)), 1 + 0.2 * way);
                weight += lightOf(@floatFromInt(g)) - lightOf(@floatFromInt(d));
                exact += (lightOf(@floatFromInt(s)) - lightOf(@floatFromInt(d))) * part;
                try testing.expectApproxEqAbs(@as(f64, @floatFromInt(d)) * (1 - part) + @as(f64, @floatFromInt(s)) * part, @as(f64, @floatFromInt(f)), 1);
                // More coverage never goes back.
                const to = @abs(@as(f64, @floatFromInt(g)) - @as(f64, @floatFromInt(d)));
                try testing.expect(to >= b.*);
                b.* = to;
                if (a == 0) try testing.expectEqual(d, g);
                if (a == 255) try testing.expectEqual(s, g);
            }
        }
        try testing.expectApproxEqRel(exact, weight, 1.0 / 30.0);
    }
}

test "ink many pixels at a time is ink one at a time, stays premultiplied, and leaves what it doesn't cover" {
    var prng: std.Random.DefaultPrng = .init(24);
    const r = prng.random();
    for (0..4000) |round| {
        const format: Format = if (round % 2 == 0) .argb8888 else .xrgb8888;
        var px: [37]u32 = undefined;
        for (&px) |*p| {
            const a = if (r.boolean()) 255 else r.int(u8);
            p.* = (Premul{ .r = r.uintAtMost(u8, a), .g = r.uintAtMost(u8, a), .b = r.uintAtMost(u8, a), .a = a }).pixel();
        }
        var cov: [37]u8 = undefined;
        for (&cov) |*v| v.* = switch (r.uintLessThan(u8, 4)) {
            0 => 0,
            1 => 255,
            else => r.int(u8),
        };
        const alpha = if (r.boolean()) 255 else r.int(u8);
        const color: Premul = .{ .r = r.uintAtMost(u8, alpha), .g = r.uintAtMost(u8, alpha), .b = r.uintAtMost(u8, alpha), .a = alpha };
        const ink: Ink = .init(color, if (r.boolean()) .{} else .{ .light = r.float(f32), .dark = r.float(f32) });
        var one = px;
        for (&one, cov) |*p, v| inkRow(format, p[0..1], &.{v}, &ink);
        var got = px;
        inkRow(format, &got, &cov, &ink);
        try testing.expectEqualSlices(u32, &one, &got);
        // And as a letter, with its own steps.
        var whole = px;
        var c: Canvas = .init(&whole, 37, 1, format, .one);
        const w = r.intRangeAtMost(u32, 1, 30);
        c.letter(3, 0, w, 1, cov[3..][0..w], w, &ink);
        try testing.expectEqualSlices(u32, px[0..3], whole[0..3]);
        try testing.expectEqualSlices(u32, one[3..][0..w], whole[3..][0..w]);
        try testing.expectEqualSlices(u32, px[3 + w ..], whole[3 + w ..]);
        for (got, px, cov) |v, was, k| {
            const p = Premul.fromPixel(v);
            if (k == 0) try testing.expectEqual(was, v);
            if (format == .argb8888) try testing.expect(p.r <= p.a and p.g <= p.a and p.b <= p.a) else if (k != 0 and alpha != 0) try testing.expectEqual(@as(u8, 255), p.a);
            // Covered whole, it is what `over` gives, give or take the rounding.
            if (k == 255 and alpha != 0) {
                const want = Premul.fromPixel(over(format, was, color));
                for ([_]u8{ p.r, p.g, p.b, p.a }, [_]u8{ want.r, want.g, want.b, want.a }) |x, y| try testing.expect(@max(x, y) - @min(x, y) <= 1);
            }
        }
    }
}

test "a letter paints what blending each of its pixels paints, at every width and at the canvas's edges" {
    const w = 97;
    const h = 24;
    var prng: std.Random.DefaultPrng = .init(22);
    const rng = prng.random();
    var a: [w * h]u32 = undefined;
    var b: [w * h]u32 = undefined;
    var cov: [80 * 20]u8 = undefined;
    for (0..6000) |i| {
        const gw: u32 = @intCast(1 + i % 75);
        const gh = rng.intRangeAtMost(u32, 1, 20);
        const stride = gw + rng.uintLessThan(u32, 5);
        for (&cov) |*v| v.* = switch (rng.int(u2)) {
            0 => 0,
            1 => 255,
            else => rng.int(u8),
        };
        // Exactly as long as it must be.
        const mask = cov[0 .. stride * (gh - 1) + gw];
        for (&a) |*p| p.* = rng.int(u32);
        b = a;
        var c = Canvas.init(&b, w, h, if (i % 2 == 0) .argb8888 else .xrgb8888, .one);
        if (i % 3 == 0) c.clip = .sized(5, 3, 80, 15);
        const al: u8 = if (i % 4 < 2) 255 else rng.int(u8);
        const ink: Premul = .{ .a = al, .r = rng.uintAtMost(u8, al), .g = al, .b = rng.uintAtMost(u8, al) };
        const x = rng.intRangeAtMost(i32, -10, w);
        const y = rng.intRangeAtMost(i32, -10, h);
        c.mask(x, y, gw, gh, mask, stride, ink);
        for (0..gh) |row| for (0..gw) |col| {
            const px = x + @as(i32, @intCast(col));
            const py = y + @as(i32, @intCast(row));
            const v = mask[row * stride + col];
            if (v == 0 or al == 0 or px < c.clip.x0 or py < c.clip.y0 or px >= c.clip.x1 or py >= c.clip.y1) continue;
            const d = &a[@as(usize, @intCast(py)) * w + @as(usize, @intCast(px))];
            d.* = over(c.format, d.*, if (v == 255) ink else ink.scale(v));
        };
        try testing.expect(std.mem.eql(u32, &a, &b));
    }
}

test "a screen of cards keeps all its shadows, and the one drawn longest ago makes room" {
    const cache = try testing.allocator.create(PaintCache);
    defer testing.allocator.destroy(cache);
    cache.* = .{};
    var pixels: [120 * 90]u32 = undefined;
    var c = Canvas.init(&pixels, 120, 90, .argb8888, .one);
    c.cache = cache;
    const draw = struct {
        fn f(canvas: *Canvas, i: usize) void {
            canvas.shadowOf(.{ .x = 20, .y = 20, .w = 40, .h = 30 }, .{ .radius = 6, .exponent = 5, .fill = .white }, .{ .dx = @floatFromInt(i), .blur = 8, .color = .black });
        }
    }.f;
    const has = struct {
        fn f(canvas: *const Canvas, i: usize) bool {
            return canvas.shadowCached(.{ .x = 20, .y = 20, .w = 40, .h = 30 }, .{ .radius = 6, .exponent = 5, .fill = .white }, .{ .dx = @floatFromInt(i), .blur = 8, .color = .black });
        }
    }.f;
    const n = ShadowTiles.few;
    for (0..n) |i| draw(&c, i);
    for (0..n) |i| try testing.expect(has(&c, i));
    draw(&c, 0);
    draw(&c, n);
    try testing.expect(has(&c, 0) and !has(&c, 1) and has(&c, 2) and has(&c, n));
}

test "what drawing keeps is given back, and the same shadow and path are painted again" {
    var pixels: [2][300 * 200]u32 = undefined;
    const box: Rect = .{ .x = 20, .y = 20, .w = 260, .h = 150 };
    const shadow: Shadow = .{ .dy = 4, .blur = 12, .color = .black };
    for (&pixels, 0..) |*p, i| {
        @memset(p, 0xffffffff);
        var c = Canvas.init(p, 300, 200, .xrgb8888, .one);
        c.shadowOf(box, .{ .radius = 9, .exponent = 5, .fill = .white }, shadow);
        try testing.expect(c.shadowCached(box, .{ .radius = 9, .exponent = 5, .fill = .white }, shadow));
        try testing.expect(std.mem.indexOfNone(u8, std.mem.asBytes(&shared_cache.shadows.masks), &.{0}) != null);
        if (i == 0) {
            giveBack();
            try testing.expect(!c.shadowCached(box, .{ .radius = 9, .exponent = 5, .fill = .white }, shadow));
            // Whole pages of it are as at the start of the program: one byte everywhere, which one is up to the compiler.
            const masks = std.mem.asBytes(&shared_cache.shadows.masks);
            const page = std.heap.pageSize();
            const from = std.mem.alignForward(usize, @intFromPtr(masks.ptr), page) - @intFromPtr(masks.ptr);
            try testing.expect(std.mem.allEqual(u8, masks[from..][0 .. masks.len - page * 2], masks[from]));
        }
    }
    try testing.expectEqualSlices(u32, &pixels[0], &pixels[1]);
}

test "a panel's big shadow at 200% is kept, and takes no card's place" {
    const cache = try testing.allocator.create(PaintCache);
    defer testing.allocator.destroy(cache);
    cache.* = .{};
    const pixels = try testing.allocator.alloc(u32, 900 * 700);
    defer testing.allocator.free(pixels);
    var c = Canvas.init(pixels, 900, 700, .xrgb8888, .{ .per120 = 240 });
    c.cache = cache;
    const style: BoxStyle = .{ .radius = 14, .fill = .white };
    const card: Rect = .{ .x = 20, .y = 20, .w = 40, .h = 30 };
    c.shadowOf(card, style, .{ .blur = 8, .color = .black });
    // Three panels' shadows, each further to the side: the last two are kept.
    const panel: Rect = .{ .x = 50, .y = 40, .w = 330, .h = 240 };
    const cast = struct {
        fn f(i: usize) Shadow {
            return .{ .dx = @floatFromInt(i), .dy = 8, .blur = 32, .color = .black };
        }
    }.f;
    for (0..3) |i| {
        c.shadowOf(panel, style, cast(i));
        try testing.expect(c.shadowCached(panel, style, cast(i)));
    }
    try testing.expect(c.shadowCached(card, style, .{ .blur = 8, .color = .black }));
    try testing.expect(!c.shadowCached(panel, style, cast(0)));
    // One of another size is the same but for its middle.
    try testing.expect(c.shadowCached(.{ .x = 9, .y = 30, .w = 371, .h = 215 }, style, cast(2)));
}

test "a menu that grows open has one shadow, at 100, 150 and 200%, not one for every size" {
    const cache = try testing.allocator.create(PaintCache);
    defer testing.allocator.destroy(cache);
    const pixels = try testing.allocator.alloc(u32, 480 * 700);
    defer testing.allocator.free(pixels);
    for ([_]u32{ 120, 180, 240 }) |per| {
        var c = Canvas.init(pixels, 480, 700, .xrgb8888, .{ .per120 = per });
        cache.* = .{};
        c.cache = cache;
        const style: BoxStyle = .{ .radius = 18, .fill = .white };
        const sh: Shadow = .{ .dy = 7, .blur = 22, .color = .black };
        c.shadowOf(.{ .x = 28, .y = 21, .w = 130, .h = 120 }, style, sh);
        for (0..8) |i| {
            const more: f32 = @floatFromInt(i * 7);
            try testing.expect(c.shadowCached(.{ .x = 28, .y = 21, .w = 130 + more, .h = 120 + 2 * more }, style, sh));
        }
    }
}

test "a picture's thin line stays when it is drawn small" {
    // One white row in 64, drawn 8 high: it was there or gone by where it lay.
    for (0..64) |line| {
        var from: [64 * 64]u32 = @splat(0xff000000);
        @memset(from[line * 64 ..][0..64], 0xffffffff);
        var px: [8 * 8]u32 = undefined;
        var c = testCanvas(&px, 8, 8, .xrgb8888, .one);
        c.image(.{ .w = 8, .h = 8 }, 0, 2, .{ .pixels = &from, .width = 64, .height = 64 }, 1);
        try testing.expectEqual(32, px[line / 8 * 8] & 0xff);
    }
}

test "a border goes from faint to sharp on any fill, and lets the fill through" {
    var px: [40 * 40]u32 = undefined;
    for ([_]u24{ 0x101116, 0x20222c, 0x000000, 0x3355cc, 0x888888, 0xffffff, 0xf1f3f8, 0xffcc00, 0x767676 }) |hex| {
        const fill = Color.hex(hex);
        try testing.expectEqual(Border{}, Border.on(fill, 0));
        try testing.expectEqual(Border{}, Border.lit(fill, std.math.nan(f32)));
        var before: f32 = 1;
        for ([_]f32{ 0.1, 0.2, 0.5, 1, 7 }) |strength| {
            // What is behind the box makes no difference.
            for ([_]Color{ .black, .white }) |behind| {
                var c = testCanvas(&px, 40, 40, .xrgb8888, .{ .per120 = 180 });
                c.clear(c.clip, behind);
                c.box(.{ .w = 26, .h = 26 }, .{ .radius = 6, .fill = fill, .border = .on(fill, strength) });
                const edge = Premul.fromPixel(px[20 * 40]).straight();
                const inside = Premul.fromPixel(px[20 * 40 + 1]).straight();
                try testing.expect(inside.eql(fill));
                const got = color_mod.contrast(edge, fill);
                try testing.expectApproxEqAbs(std.math.pow(f32, 3, @min(strength, 1)), got, 0.12);
                try testing.expect(got >= before - 0.001);
                if (behind.r == 1) before = got;
            }
        }
    }
}

test "an edge has the contrast it is asked for in the pixels, and no more than it takes" {
    var prng: std.Random.DefaultPrng = .init(24);
    const r = prng.random();
    var px: [6 * 6]u32 = undefined;
    for (0..3000) |n| {
        const fill: Color = if (n < 256) .hex(@intCast(n * 0x010101)) else .hex(r.int(u24));
        const strength = if (n < 256 or n % 7 == 0) 1 else 0.05 + r.float(f32);
        const wanted = std.math.pow(f32, 3, @min(strength, 1));
        const edge: Border = .on(fill, strength);
        var c = testCanvas(&px, 6, 6, .xrgb8888, .one);
        c.clear(c.clip, .black);
        c.box(.{ .w = 6, .h = 6 }, .{ .fill = fill, .border = edge });
        const inside = Premul.fromPixel(px[3 * 6 + 3]).straight();
        try testing.expectEqual(fill.pixel(), px[3 * 6 + 3]);
        try testing.expect(color_mod.contrast(Premul.fromPixel(px[3 * 6]).straight(), inside) >= wanted - 1e-4);
        // One step fainter falls short.
        var fainter = edge;
        fainter.color.a -= 1.0 / 255.0;
        c.box(.{ .w = 6, .h = 6 }, .{ .fill = fill, .border = fainter });
        try testing.expect(color_mod.contrast(Premul.fromPixel(px[3 * 6]).straight(), inside) < wanted);
    }
    // A see-through fill over what is known: the edge is worked out from what is seen of both.
    for (0..2000) |n| {
        const fill = Color.hex(r.int(u24)).withAlpha(if (n % 2 == 0) 0.88 else r.float(f32));
        const behind: Color = switch (n % 5) {
            0 => .black,
            1 => .white,
            else => .hex(r.int(u24)),
        };
        var c = testCanvas(&px, 6, 6, .argb8888, .one);
        c.clear(c.clip, behind);
        c.box(.{ .w = 6, .h = 6 }, .{ .fill = fill, .border = .on(fill.on(behind), 1) });
        const inside = Premul.fromPixel(px[3 * 6 + 3]).straight();
        try testing.expect(inside.eql(fill.on(behind)));
        // Rounded twice, so a hundredth may be lost at most in the light ones, and four in near black.
        try testing.expect(color_mod.contrast(Premul.fromPixel(px[3 * 6]).straight(), inside) >= 2.95);
    }
    // Not a colour, or not on the scale: something is drawn, and nothing stops.
    for ([_]f32{ std.math.nan(f32), std.math.inf(f32), -3, 9 }) |odd| {
        const a = Border.lit(.{ .r = odd, .g = 0.2, .b = 0.2, .a = 1 }, 0.5).color.a;
        try testing.expect(a >= 0 and a <= 1);
    }
}

test "a big symbol is drawn, sharp or not, whatever its size" {
    const w = 640;
    const pixels = try testing.allocator.alloc(u32, w * w);
    defer testing.allocator.free(pixels);
    const other = try testing.allocator.alloc(u32, w * w);
    defer testing.allocator.free(other);
    const box = [_][2]f32{ .{ 2, 2 }, .{ 22, 2 }, .{ 22, 22 }, .{ 2, 22 } };
    // At 505 the room for a line that moves is already more than 512; at 680 so is the box itself.
    for ([_]f32{ 480, 505, 511, 600, 680 }) |size| for ([_]f32{ 0, 0.5, 1 }) |sharp| {
        var c = testCanvas(pixels, w, w, .argb8888, .one);
        @memset(pixels, 0);
        const rect: Rect = .{ .x = 9.3, .y = 12.6, .w = size, .h = size };
        c.symbol(rect, .{ 24, 24 }, &box, &.{4}, .{ .fill = .white, .sharp = sharp });
        var sum: u64 = 0;
        for (pixels) |p| sum += p >> 24;
        const side = size * 20 / 24;
        try testing.expectApproxEqAbs(side * side, @as(f32, @floatFromInt(sum)) / 255, side * 4);
        // In the right place: the first and last rows and columns.
        const first: usize = @intFromFloat(@round(9.3 + size * 2 / 24));
        const last: usize = @intFromFloat(@round(9.3 + size * 22 / 24));
        try testing.expect(pixels[300 * w + first + 1] == 0xffffffff and pixels[300 * w + last - 2] == 0xffffffff);
        try testing.expect(pixels[300 * w + first - 2] == 0 and pixels[300 * w + last + 1] == 0);
        // A part of it is the same.
        var part = c;
        part.pixels = other;
        part.clip = .sized(30, 31, 400, 77);
        @memset(other, 0);
        part.symbol(rect, .{ 24, 24 }, &box, &.{4}, .{ .fill = .white, .sharp = sharp });
        for (31..108) |y| try testing.expectEqualSlices(u32, pixels[y * w + 30 ..][0..400], other[y * w + 30 ..][0..400]);
    };
}

test "a lit border shines most at the top of a dark box, and is darkest at the bottom of a light one" {
    var px: [30 * 30]u32 = undefined;
    for ([_]u24{ 0x20222c, 0xffffff }) |hex| {
        const fill = Color.hex(hex);
        const style: BoxStyle = .{ .radius = 7, .exponent = 2.378, .fill = fill, .border = .lit(fill, 0.6) };
        var c = testCanvas(&px, 30, 30, .argb8888, .one);
        c.box(.{ .w = 30, .h = 30 }, style);
        var last: f32 = if (hex == 0xffffff) 1 else 100;
        for ([_]usize{ 0, 10, 20, 29 }) |y| {
            const at = if (y == 0 or y == 29) y * 30 + 15 else y * 30;
            const now = color_mod.contrast(Premul.fromPixel(px[at]).straight(), fill);
            try testing.expect(if (hex == 0xffffff) now > last else now < last);
            last = now;
        }
        // Where it moves, it is drawn another way: the same at whole pixels.
        var other: [30 * 30]u32 = undefined;
        var b = testCanvas(&other, 30, 30, .argb8888, .one);
        b.boxBetween(.{ .w = 30, .h = 30 }, style, null);
        try testing.expectEqualSlices(u32, &px, &other);
        // Cut to a part, the part is the same.
        @memset(&other, 0);
        b.clip = .sized(3, 0, 11, 29);
        b.box(.{ .w = 30, .h = 30 }, style);
        for (0..29) |y| try testing.expectEqualSlices(u32, px[y * 30 + 3 ..][0..11], other[y * 30 + 3 ..][0..11]);
    }
}

/// A window with a bar in it, and a line under it, as a symbol on a field of 24.
const test_symbol = [_][2]f32{ .{ 3, 4 }, .{ 21, 4 }, .{ 21, 17 }, .{ 3, 17 }, .{ 3, 4 }, .{ 9, 4 }, .{ 9, 17 }, .{ 6, 21 }, .{ 18, 21 } };
const test_symbol_ends = [_]u32{ 5, 7, 9 };

test "a sharp symbol has nothing between full and clear on its straight lines, at every scale and place" {
    var px: [80 * 80]u32 = undefined;
    var first: [80 * 80]u32 = undefined;
    for ([_]u32{ 120, 135, 150, 165, 180, 210, 240, 300 }) |per| for ([_]f32{ 14, 16, 20, 24 }) |size| {
        var places: usize = 0;
        for ([_][2]f32{ .{ 4, 4 }, .{ 4.1, 3.93 }, .{ 4.3, 4.2 } }) |at| {
            var c = testCanvas(&px, 80, 80, .argb8888, .{ .per120 = per });
            @memset(&px, 0);
            c.symbol(.{ .x = at[0], .y = at[1], .w = size, .h = size }, .{ 24, 24 }, &test_symbol, &test_symbol_ends, .{ .stroke = .white, .stroke_width = size / 24 * 1.75, .sharp = 1 });
            // Along the middle of the left side, and up through the bar and the line below.
            var lines: [2]usize = @splat(0);
            const k = c.scale.factor() * size / 24;
            const row: usize = @intFromFloat((at[1] * c.scale.factor()) + 10.5 * k);
            const column: usize = @intFromFloat((at[0] * c.scale.factor()) + 15 * k);
            for (0..80) |i| for ([_]u32{ px[row * 80 + i], px[i * 80 + column] }, &lines) |p, *n| {
                try testing.expect(p == 0 or p == 0xffffffff);
                n.* += @intFromBool(p != 0);
            };
            // Three upright lines and three level ones, equally thick.
            const thick: usize = @intFromFloat(wholeWidth(size / 24 * 1.75 * c.scale.factor()));
            try testing.expectEqual([2]usize{ 3 * thick, 3 * thick }, lines);
            // A place that rounds to the same pixel gives the same picture.
            const near = @round(at[0] * c.scale.factor()) == @round(4 * c.scale.factor()) and @round(at[1] * c.scale.factor()) == @round(4 * c.scale.factor());
            if (places == 0) first = px else if (near) try testing.expectEqualSlices(u32, &first, &px);
            places += 1;
        }
    };
}

test "a sharp path stays within its reach, is the same cut or whole, and as before when it isn't sharp" {
    var prng: std.Random.DefaultPrng = .init(77);
    const r = prng.random();
    const w = 90;
    var a: [w * w]u32 = undefined;
    var b: [w * w]u32 = undefined;
    var points: [24][2]f32 = undefined;
    for (0..1500) |round| {
        // Steps along one axis or the other: many lines close together, and more than a grid has room for.
        const n = 2 + r.uintLessThan(usize, points.len - 1);
        points[0] = .{ r.float(f32) * 24, r.float(f32) * 24 };
        for (points[1..n], 0..) |*p, i| {
            p.* = points[i];
            p[r.uintLessThan(usize, 2)] = r.float(f32) * 24;
            if (r.uintLessThan(u8, 5) == 0) p.* = .{ r.float(f32) * 24, r.float(f32) * 24 };
        }
        if (round % 50 == 0) points[r.uintLessThan(usize, n)][0] = std.math.nan(f32);
        const ends = [_]u32{ @intCast(n / 2), @intCast(n) };
        const rect: Rect = .{ .x = 8 + r.float(f32) * 9, .y = 8 + r.float(f32) * 9, .w = 6 + r.float(f32) * 24, .h = 6 + r.float(f32) * 24 };
        var style: PathStyle = .{ .stroke = .white, .stroke_width = r.float(f32) * 3, .closed = r.boolean(), .sharp = r.float(f32) };
        if (r.boolean()) style.fill = .hexAlpha(0xff8800, 0.7);
        if (r.uintLessThan(u8, 4) == 0) style.stroke = .transparent;
        var c = testCanvas(&a, w, w, .argb8888, .{ .per120 = 120 + r.uintLessThan(u32, 121) });
        @memset(&a, 0);
        c.symbol(rect, .{ 24, 24 }, points[0..n], &ends, style);
        const reach = rect.cover(c.scale, style.reach(c.scale));
        for (a, 0..) |p, i| if (p != 0) {
            const x: i32 = @intCast(i % w);
            const y: i32 = @intCast(i / w);
            try testing.expect(x >= reach.x0 and x < reach.x1 and y >= reach.y0 and y < reach.y1);
        };
        // The canvas cuts there, so that says little. No point goes further than there is room for.
        const from = mapping(&c, rect, .{ 24, 24 }, reach);
        const to = from.sharpened(points[0..n], &ends, style.closed, style.stroke_width * c.scale.factor(), 1);
        for (points[0..n]) |p| for (from.apply(p), to.apply(p)) |was, now| {
            if (was == was) try testing.expect(@abs(now - was) <= 1.51);
        };
        // A part of it.
        var part = c;
        part.pixels = &b;
        part.clip = .sized(r.intRangeLessThan(i32, 0, 40), r.intRangeLessThan(i32, 0, 40), 20, 20);
        @memset(&b, 0);
        part.symbol(rect, .{ 24, 24 }, points[0..n], &ends, style);
        for (0..w * w) |i| {
            const x: i32 = @intCast(i % w);
            const y: i32 = @intCast(i / w);
            const in = x >= part.clip.x0 and x < part.clip.x1 and y >= part.clip.y0 and y < part.clip.y1;
            try testing.expectEqual(if (in) a[i] else 0, b[i]);
        }
        style.sharp = 0;
        @memset(&a, 0);
        c.symbol(rect, .{ 24, 24 }, points[0..n], &ends, style);
        @memset(&b, 0);
        var plain = c;
        plain.pixels = &b;
        if (!style.fill.isClear()) plain.path(rect, .{ 24, 24 }, points[0..n], &ends, style.fill);
        if (!style.stroke.isClear()) plain.stroke(rect, .{ 24, 24 }, points[0..n], &ends, style.closed, style.stroke_width, style.stroke);
        try testing.expectEqualSlices(u32, &b, &a);
    }
}

test "a circle of few pieces has clear edges on all four sides, wherever it begins" {
    const w = 40;
    var first: [w * w]u32 = undefined;
    var px: [w * w]u32 = undefined;
    // An open line that comes back. At 17 pixels its left and right sides go opposite ways.
    for ([_]usize{ 24, 40 }) |pieces| for ([_]f32{ 16, 17 }) |size| for ([_]u32{ 120, 150, 180, 240 }) |scale| for (0..4) |side| {
        var room: [41][2]f32 = undefined;
        const points = room[0 .. pieces + 1];
        for (points, 0..) |*p, i| {
            const at = @as(f32, @floatFromInt((i + side * pieces / 4) % pieces)) / @as(f32, @floatFromInt(pieces)) * std.math.tau;
            p.* = .{ 12 + 9 * @cos(at), 12 + 9 * @sin(at) };
        }
        const into = if (side == 0) &first else &px;
        var c = testCanvas(into, w, w, .argb8888, .{ .per120 = scale });
        @memset(into, 0);
        c.symbol(.{ .x = 1, .y = 1, .w = size, .h = size }, .{ 24, 24 }, points, &.{@intCast(points.len)}, .{ .stroke = .white, .stroke_width = 1.75 * size / 24, .sharp = 0.5 });
        // Where its two ends meet they smooth each other's edge a little.
        for (first, into) |a, b| try testing.expect(@abs(@as(i32, @intCast(a >> 24)) - @as(i32, @intCast(b >> 24))) <= 16);
        // From the middle out, each way, some pixel is the line's alone.
        const middle: usize = @trunc((1 + size / 2) * c.scale.factor());
        for ([_][2]i32{ .{ 1, 0 }, .{ -1, 0 }, .{ 0, 1 }, .{ 0, -1 } }) |way| {
            var most: u32 = 0;
            for (0..middle) |far| {
                const x: usize = @intCast(@as(i32, @intCast(middle)) + way[0] * @as(i32, @intCast(far)));
                const y: usize = @intCast(@as(i32, @intCast(middle)) + way[1] * @as(i32, @intCast(far)));
                most = @max(most, into[y * w + x] >> 24);
            }
            try testing.expect(most >= 180);
        }
    };
}

test "a path in several squares is the path in one, and any part of it the same" {
    const w = 1300;
    const px = try testing.allocator.alloc(u32, w * w);
    defer testing.allocator.free(px);
    const other = try testing.allocator.alloc(u32, w * w);
    defer testing.allocator.free(other);
    // A ring: its hole has to stay one across the squares.
    var ring: [400][2]f32 = undefined;
    for (&ring, 0..) |*p, i| {
        const a = @as(f32, @floatFromInt(i % 200)) / 200 * 2 * std.math.pi;
        p.* = if (i < 200) .{ 12 + 11 * @cos(a), 12 + 11 * @sin(a) } else .{ 12 + 5 * @cos(-a), 12 + 5 * @sin(-a) };
    }
    @memset(px, 0xff000000);
    var c: Canvas = .init(px, w, w, .xrgb8888, .one);
    c.tone = .plain;
    const rect: Rect = .{ .x = 3.4, .y = 5.7, .w = 1240, .h = 1240 };
    c.path(rect, .{ 24, 24 }, &ring, &.{ 200, 400 }, .white);
    var sum: f64 = 0;
    for (px) |p| sum += @floatFromInt(p & 0xff);
    const k = 1240.0 / 24.0;
    try testing.expectApproxEqRel(std.math.pi * (121.0 - 25.0) * k * k, sum / 255, 0.001);
    // No seam where two squares meet: along the ring's middle all is white.
    for (0..720) |i| {
        const a = @as(f32, @floatFromInt(i)) / 720 * 2 * std.math.pi;
        const x: usize = @intFromFloat(3.4 + (12 + 8 * @cos(a)) * k);
        const y: usize = @intFromFloat(5.7 + (12 + 8 * @sin(a)) * k);
        try testing.expectEqual(@as(u32, 0xffffffff), px[y * w + x]);
    }
    try testing.expectEqual(@as(u32, 0xff000000), px[625 * w + 625]);
    @memset(other, 0xff000000);
    c.pixels = other;
    c.clip = .sized(480, 500, 300, 90);
    c.path(rect, .{ 24, 24 }, &ring, &.{ 200, 400 }, .white);
    for (500..590) |y| try testing.expectEqualSlices(u32, px[y * w + 480 ..][0..300], other[y * w + 480 ..][0..300]);
}

test "a line is as heavy as it is thick, down to a hairline" {
    var px: [40 * 40]u32 = undefined;
    for ([_]f32{ 0.2, 0.5, 0.8, 1, 1.4, 2, 5 }) |width| for ([_]f32{ 0, 0.3, 0.5 }) |at| {
        var c = testCanvas(&px, 40, 40, .xrgb8888, .one);
        c.tone = .plain;
        c.stroke(.{ .w = 40, .h = 40 }, .{ 40, 40 }, &.{ .{ -9, 20 + at }, .{ 49, 20 + at } }, &.{2}, false, width, .white);
        var sum: f32 = 0;
        for (0..40) |y| sum += @floatFromInt(px[y * 40 + 20] & 0xff);
        try testing.expectApproxEqAbs(width, sum / 255, 0.012);
    };
}

test "a sharp circle's four sides are as clear as a square's, however finely it is cut" {
    var px: [40 * 40]u32 = undefined;
    for ([_]usize{ 48, 90, 300 }) |n| for ([_]f32{ 14, 16, 20, 24 }) |size| {
        var points: [300][2]f32 = undefined;
        for (points[0..n], 0..) |*p, i| {
            const a = @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(n)) * 2 * std.math.pi;
            p.* = .{ 12 + 9 * @cos(a), 12 + 9 * @sin(a) };
        }
        var c = testCanvas(&px, 40, 40, .xrgb8888, .one);
        c.tone = .plain;
        c.symbol(.{ .x = 6, .y = 6, .w = size, .h = size }, .{ 24, 24 }, points[0..n], &.{@intCast(n)}, .{ .stroke = .white, .stroke_width = 1, .closed = true, .sharp = 1 });
        // Through the middle both ways: two clear pixels each, and next to nothing beside them.
        const middle: usize = @intFromFloat(6 + size / 2);
        for (0..2) |way| {
            var clear: usize = 0;
            for (0..40) |i| {
                const v = (if (way == 0) px[middle * 40 + i] else px[i * 40 + middle]) & 0xff;
                clear += @intFromBool(v > 225);
                try testing.expect(v > 225 or v < 40);
            }
            try testing.expectEqual(@as(usize, 2), clear);
        }
    };
}

test "a shadow of any size, from the mask of another, is the one worked out in full" {
    const width = 720;
    const height = 560;
    const cache = try testing.allocator.create(PaintCache);
    defer testing.allocator.destroy(cache);
    cache.* = .{};
    const with = try testing.allocator.alloc(u32, width * height);
    defer testing.allocator.free(with);
    const without = try testing.allocator.alloc(u32, width * height);
    defer testing.allocator.free(without);
    var reused: usize = 0;
    for ([_]u32{ 120, 150, 240 }) |per| for ([_]f32{ 2, 3.3 }) |e| for ([_]f32{ 0, 1 }) |fill| for ([_]f32{ 0, 8, 20 }) |blur| {
        var c = Canvas.init(with, width, height, .argb8888, .{ .per120 = per });
        c.cache = cache;
        cache.shadows.tiles = @splat(.{});
        const style: BoxStyle = .{ .fill = .hexAlpha(0xffffff, fill), .radius = 14, .exponent = e };
        const sh: Shadow = .{ .dx = -0.5, .dy = 8, .blur = blur, .spread = if (e == 2) 0 else 0.5, .color = .black };
        for ([_][2]f32{ .{ 270, 170 }, .{ 271, 171 }, .{ 255, 190 }, .{ 236, 163 }, .{ 200, 140 }, .{ 60, 61 }, .{ 30, 200 } }, 0..) |size, i| {
            const rect: Rect = .{ .x = 30, .y = 30, .w = size[0], .h = size[1] };
            @memset(with, 0);
            @memset(without, 0);
            // Some only in part, across the middle.
            c.clip = if (i % 3 == 2) .{ .x0 = 40, .y0 = 20, .x1 = 330, .y1 = 420 } else c.whole();
            var plain = c;
            plain.cache = null;
            plain.pixels = without;
            if (c.shadowCached(rect, style, sh)) reused += 1;
            c.shadowOf(rect, style, sh);
            plain.shadowOf(rect, style, sh);
            try testing.expectEqualSlices(u32, without, with);
        }
    };
    try testing.expect(reused > 60);
}
