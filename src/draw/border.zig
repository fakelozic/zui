//! The edge of a box: its colour, its width, and how it is mixed with the fill.

const std = @import("std");
const color_mod = @import("color.zig");

const Color = color_mod.Color;
const Premul = color_mod.Premul;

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
};

/// Its colours along a box from `y0` to `y1`, over `fill` or beside it.
pub fn inksOf(b: Border, fill: Premul, y0: i32, y1: i32) Inks {
    const first: Inks = .{ .fill = if (b.over) fill else .zero, .top = b.color };
    const last = b.bottom orelse return first;
    const rows: f32 = @floatFromInt(@max(y1 - y0 - 1, 1));
    return .{ .fill = first.fill, .top = b.color, .bottom = last, .y0 = y0, .share = 1 / rows };
}

/// Whether anything of it is seen.
pub fn shows(b: Border) bool {
    return !b.color.isClear() or !(b.bottom orelse Color.transparent).isClear();
}

/// The colours of a border from the top of its box to the bottom.
pub const Inks = struct {
    fill: Premul,
    top: Color,
    bottom: ?Color = null,
    y0: i32 = 0,
    share: f32 = 0,

    /// The colour in row `y`.
    pub fn at(s: *const Inks, y: usize) Premul {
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
