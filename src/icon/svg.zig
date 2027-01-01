//! An icon's file, read: `Drawing` holds what an SVG says, ready to be painted at any size (paint.zig).
//!
//! It knows what icon files are made of (counted in 52,000 of them, 1 January 2027): shapes, groups, gradients, strokes, clips,
//! masks, soft shadows, `use`, pictures inside, and the style rules KDE's icons have their colours in. It doesn't know letters,
//! patterns, scripts or anything that moves, and it never loads another file. `Drawing.lacks` says if it met something it can't draw.
//!
//! **Files are not trusted.** How many things, how deep and how big is bounded, so a small file can't ask for much.

const std = @import("std");
const draw = @import("draw");
const xml = @import("xml.zig");
const shape = @import("shape.zig");
const Work = @import("work.zig").Work;

const Color = draw.Color;
const Matrix = shape.Matrix;

/// What a thing in the file is.
pub const Tag = enum { svg, g, a, @"switch", defs, symbol, use, path, rect, circle, ellipse, line, polyline, polygon, image, linearGradient, radialGradient, stop, clipPath, mask, filter, feGaussianBlur, feColorMatrix, feFlood, feOffset, feComposite, feBlend, feMerge, feMergeNode, other };

/// What can be said about a thing, in the file's own words.
pub const Key = enum { id, class, d, x, y, x1, y1, x2, y2, cx, cy, r, rx, ry, fx, fy, fr, dx, dy, width, height, points, viewBox, preserveAspectRatio, transform, href, offset, gradientUnits, gradientTransform, spreadMethod, clipPathUnits, maskUnits, maskContentUnits, filterUnits, primitiveUnits, in, in2, result, stdDeviation, type, values, operator, mode, k1, k2, k3, k4, color, fill, stroke, opacity, @"fill-opacity", @"stroke-opacity", @"fill-rule", @"clip-rule", @"stroke-width", @"stroke-linecap", @"stroke-linejoin", @"stroke-miterlimit", @"stroke-dasharray", @"stroke-dashoffset", @"stop-color", @"stop-opacity", @"flood-color", @"flood-opacity", display, visibility, @"clip-path", mask, filter, @"mix-blend-mode", @"mask-type", @"paint-order", @"vector-effect", @"color-interpolation-filters", @"color-interpolation", requiredExtensions, systemLanguage };

/// One thing in the file, in the order of the file: its children come right after it.
pub const Node = struct {
    tag: Tag,
    /// One past its last descendant.
    end: u32 = 0,
    /// What it is in. The first thing is in itself.
    up: u32 = 0,
    /// What is said about it: a part of `Drawing.said`, each key once.
    from: u32,
    len: u32 = 0,
    /// How many bytes all of that is: what it costs to go through it.
    bytes: u32 = 0,
};

/// What is wrong with a file.
pub const Error = error{
    /// It is no SVG, or says nothing about its size.
    NotSvg,
    /// It holds more than an icon ever does.
    TooMuch,
    OutOfMemory,
};

/// The largest file that is read.
pub const most_bytes = 4 << 20;
const most_nodes = 50_000;
/// How deep things may lie in each other.
pub const most_deep = 200;

/// An icon's file, read.
pub const Drawing = struct {
    arena: std.heap.ArenaAllocator,
    nodes: []const Node = &.{},
    said: []const Said = &.{},
    ids: std.StringHashMapUnmanaged(u32) = .empty,
    /// The part of the plane that is shown: x, y, width, height.
    view: [4]f32 = .{ 0, 0, 0, 0 },
    /// How big it says it is.
    size: [2]f32 = .{ 0, 0 },
    /// It has something in it that isn't drawn: letters, a pattern, a picture that is no PNG. Another file may be better.
    lacks: bool = false,

    /// One word about a thing.
    pub const Said = struct { key: Key, value: []const u8 };

    /// Reads `bytes`, an SVG or one that is packed (`.svgz`). They needn't stay. `deinit` frees it.
    pub fn read(gpa: std.mem.Allocator, bytes: []const u8) Error!Drawing {
        var d: Drawing = .{ .arena = .init(gpa) };
        errdefer d.arena.deinit();
        const a = d.arena.allocator();
        const text = if (bytes.len > 2 and bytes[0] == 0x1f and bytes[1] == 0x8b) try unpack(a, bytes) else if (bytes.len > most_bytes) return error.TooMuch else try a.dupe(u8, bytes);
        var b: Builder = .{ .d = &d, .a = a, .r = .{ .s = text } };
        try b.all();
        return d;
    }

    /// Frees it.
    pub fn deinit(d: *Drawing) void {
        d.arena.deinit();
        d.* = undefined;
    }

    /// What the thing `i` says about `key`.
    pub fn get(d: *const Drawing, i: u32, key: Key) ?[]const u8 {
        const n = &d.nodes[i];
        for (d.said[n.from..][0..n.len]) |*s| if (s.key == key) return s.value;
        return null;
    }

    /// A length of the thing `i`, in the file's units. `of` is what 100 % is.
    pub fn length(d: *const Drawing, i: u32, key: Key, of: f32) ?f32 {
        return lengthOf(d.get(i, key) orelse return null, of);
    }

    /// The thing that `value`, a `#name` or `url(#name)`, points at.
    pub fn target(d: *const Drawing, value: []const u8) ?u32 {
        var v = std.mem.trim(u8, value, space);
        if (std.mem.startsWith(u8, v, "url(")) v = std.mem.trim(u8, v[4 .. std.mem.findScalar(u8, v, ')') orelse return null], " \"'");
        if (v.len < 2 or v[0] != '#') return null;
        return d.ids.get(v[1..]);
    }

    /// Whether the thing `i` is in the class `name`.
    pub fn inClass(d: *const Drawing, i: u32, name: []const u8) bool {
        var all = std.mem.tokenizeAny(u8, d.get(i, .class) orelse return false, space);
        while (all.next()) |c| if (std.mem.eql(u8, c, name)) return true;
        return false;
    }
};

const space = " \t\r\n";

fn unpack(a: std.mem.Allocator, bytes: []const u8) Error![]const u8 {
    var in: std.Io.Reader = .fixed(bytes);
    var buf: [std.compress.flate.max_window_len]u8 = undefined;
    var z: std.compress.flate.Decompress = .init(&in, .gzip, &buf);
    return z.reader.allocRemaining(a, .limited(most_bytes)) catch |e| switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.StreamTooLong => error.TooMuch,
        error.ReadFailed => error.NotSvg,
    };
}

/// Makes a `Drawing`.
const Builder = struct {
    d: *Drawing,
    a: std.mem.Allocator,
    r: xml.Reader,
    nodes: std.ArrayList(Node) = .empty,
    said: std.ArrayList(Drawing.Said) = .empty,
    /// Every byte that is gone through once more than it stands in the file, or kept once more.
    work: Work = .{ .left = 4 * most_bytes },
    /// The rules of `<style>`: a class, and what it says.
    rules: std.ArrayList(struct { class: []const u8, body: []const u8 }) = .empty,

    fn all(b: *Builder) Error!void {
        // The rules first: they may stand after what they are about.
        if (std.mem.find(u8, b.r.s, "<style") != null or std.mem.find(u8, b.r.s, ":style") != null) try b.styles();
        b.r = .{ .s = b.r.s };
        var stack: [most_deep]u32 = undefined;
        var deep: usize = 0;
        while (b.r.next()) |piece| switch (piece) {
            .text => {},
            .open => |o| {
                // What an editor keeps for itself, and words about the picture.
                const tag = tagOf(o.name);
                if (tag == .other) switch (classify(local(o.name))) {
                    .ours => {},
                    // One of several ways to show the same: another is taken.
                    .lacks => if (deep > 0 and b.nodes.items[stack[deep - 1]].tag != .@"switch") {
                        b.d.lacks = true;
                    },
                };
                if (deep == 0 and tag != .svg) {
                    if (!o.alone) b.skip(o.name);
                    continue;
                }
                if (b.nodes.items.len >= most_nodes) return error.TooMuch;
                const i: u32 = @intCast(b.nodes.items.len);
                try b.nodes.append(b.a, .{ .tag = tag, .up = if (deep > 0) stack[deep - 1] else 0, .from = @intCast(b.said.items.len) });
                try b.say(i, o.inside);
                b.nodes.items[i].end = i + 1;
                if (tag == .other) {
                    // None of it is drawn.
                    if (!o.alone) b.skip(o.name);
                } else if (!o.alone) {
                    if (deep == stack.len) return error.TooMuch;
                    stack[deep] = i;
                    deep += 1;
                }
            },
            .close => |name| {
                if (deep == 0) continue;
                // One that closes nothing that is open is passed over.
                const tag = tagOf(name);
                if (tag == .other) continue;
                var k = deep;
                while (k > 0) {
                    k -= 1;
                    if (b.nodes.items[stack[k]].tag == tag) {
                        for (stack[k..deep]) |i| b.nodes.items[i].end = @intCast(b.nodes.items.len);
                        deep = k;
                        break;
                    }
                }
                if (deep == 0) break;
            },
        };
        for (stack[0..deep]) |i| b.nodes.items[i].end = @intCast(b.nodes.items.len);
        if (b.nodes.items.len == 0) return error.NotSvg;
        b.d.nodes = b.nodes.items;
        b.d.said = b.said.items;
        try b.measure();
    }

    /// Passes over everything up to the end of `name`.
    fn skip(b: *Builder, name: []const u8) void {
        var deep: usize = 1;
        while (b.r.next()) |piece| switch (piece) {
            .text => {},
            .open => |o| if (!o.alone and std.mem.eql(u8, o.name, name)) {
                deep += 1;
            },
            .close => |n| if (std.mem.eql(u8, n, name)) {
                deep -= 1;
                if (deep == 0) return;
            },
        };
    }

    fn styles(b: *Builder) Error!void {
        while (b.r.next()) |piece| {
            if (piece != .open or piece.open.alone or !std.mem.eql(u8, local(piece.open.name), "style")) continue;
            while (b.r.next()) |inner| switch (inner) {
                .text => |raw| try b.sheet(try b.plain(raw)),
                .close => break,
                .open => {},
            };
        }
    }

    fn sheet(b: *Builder, css: []const u8) Error!void {
        var rest = css;
        while (std.mem.findScalar(u8, rest, '{')) |from| {
            const to = std.mem.findScalarPos(u8, rest, from, '}') orelse return;
            var names = rest[0..from];
            if (std.mem.findLast(u8, names, "*/")) |c| names = names[c + 2 ..];
            var all_names = std.mem.splitScalar(u8, names, ',');
            while (all_names.next()) |raw| {
                const name = std.mem.trim(u8, raw, space);
                // No icon file has any other kind.
                if (name.len < 2 or name[0] != '.' or std.mem.findAny(u8, name[1..], " .#>+~:[") != null) continue;
                if (b.rules.items.len >= 4096) return error.TooMuch;
                try b.rules.append(b.a, .{ .class = name[1..], .body = rest[from + 1 .. to] });
            }
            rest = rest[to + 1 ..];
        }
    }

    /// Everything about one thing: what stands in its tag, then the rules for its classes, then its own style.
    fn say(b: *Builder, i: u32, inside: []const u8) Error!void {
        var at: xml.Attributes = .{ .s = inside };
        var style: ?[]const u8 = null;
        var class: ?[]const u8 = null;
        while (at.next()) |kv| {
            if (std.mem.eql(u8, kv[0], "style")) {
                style = try b.plain(kv[1]);
                continue;
            }
            const key = keyOf(kv[0]) orelse continue;
            const value = try b.plain(kv[1]);
            try b.add(i, key, value);
            if (key == .class) class = value;
            if (key == .id and value.len > 0) {
                const got = try b.d.ids.getOrPut(b.a, value);
                if (!got.found_existing) got.value_ptr.* = i;
            }
        }
        if (class) |names| if (b.rules.items.len > 0) {
            try b.work.spend(b.rules.items.len * (1 + names.len / 4));
            for (b.rules.items) |rule| {
                var each = std.mem.tokenizeAny(u8, names, space);
                while (each.next()) |name| if (std.mem.eql(u8, name, rule.class)) try b.words(i, rule.body);
            }
        };
        if (style) |s| try b.words(i, s);
    }

    /// The last word on a thing counts, and only that is kept.
    fn add(b: *Builder, i: u32, key: Key, value: []const u8) Error!void {
        const node = &b.nodes.items[i];
        const long: u32 = @intCast(value.len);
        for (b.said.items[node.from..]) |*s| if (s.key == key) {
            node.bytes -= @intCast(s.value.len);
            node.bytes += long;
            s.value = value;
            return;
        };
        if (b.said.items.len >= 8 * most_nodes) return error.TooMuch;
        try b.said.append(b.a, .{ .key = key, .value = value });
        node.len += 1;
        node.bytes += long;
    }

    /// `fill:#fff; stroke:none`
    fn words(b: *Builder, i: u32, s: []const u8) Error!void {
        try b.work.spend(s.len);
        var all_words = std.mem.splitScalar(u8, s, ';');
        while (all_words.next()) |word| {
            const colon = std.mem.findScalar(u8, word, ':') orelse continue;
            const key = keyOf(std.mem.trim(u8, word[0..colon], space)) orelse continue;
            var value = std.mem.trim(u8, word[colon + 1 ..], space);
            if (std.mem.cutSuffix(u8, value, "!important")) |v| value = std.mem.trimEnd(u8, v, space);
            try b.add(i, key, value);
        }
    }

    fn plain(b: *Builder, raw: []const u8) Error![]const u8 {
        if (std.mem.findScalar(u8, raw, '&') == null) return raw;
        // Each name is looked for among all of them, from the first on.
        try b.work.spend(std.mem.countScalar(u8, raw, '&') * (b.r.names.len / 4));
        const gpa = b.d.arena.child_allocator;
        const buf = try gpa.alloc(u8, raw.len * 2 + b.r.names.len + 64);
        defer gpa.free(buf);
        const s = b.r.plain(raw, buf) orelse return error.TooMuch;
        try b.work.spend(s.len);
        return b.a.dupe(u8, s);
    }

    /// The part that is shown, and how big the file says it is.
    fn measure(b: *Builder) Error!void {
        const d = b.d;
        var view: ?[4]f32 = null;
        if (d.get(0, .viewBox)) |s| {
            var v: [4]f32 = undefined;
            if (numbers(s, &v) == 4 and v[2] > 0 and v[3] > 0) view = v;
        }
        // "100%" says nothing about a file's own size.
        const w = d.length(0, .width, 0) orelse 0;
        const h = d.length(0, .height, 0) orelse 0;
        const v: [4]f32 = view orelse .{ 0, 0, if (w > 0) w else 100, if (h > 0) h else 100 };
        d.view = v;
        d.size = .{ if (w > 0) w else if (h > 0) h * v[2] / v[3] else v[2], if (h > 0) h else if (w > 0) w * v[3] / v[2] else v[3] };
        for (d.view) |n| if (!(@abs(n) < 1e6)) return error.NotSvg;
        for (d.size) |n| if (!(n > 0 and n < 1e6)) return error.NotSvg;
    }
};

fn local(name: []const u8) []const u8 {
    return if (std.mem.cutPrefix(u8, name, "svg:")) |n| n else name;
}

fn tagOf(name: []const u8) Tag {
    return std.meta.stringToEnum(Tag, local(name)) orelse .other;
}

fn keyOf(name: []const u8) ?Key {
    if (std.mem.eql(u8, name, "xlink:href")) return .href;
    return std.meta.stringToEnum(Key, name);
}

/// Whether something unknown is missed in the picture.
fn classify(name: []const u8) enum { ours, lacks } {
    for ([_][]const u8{ "text", "flowRoot", "pattern", "foreignObject", "feMorphology", "feTurbulence", "feDiffuseLighting", "feSpecularLighting", "feDisplacementMap", "feImage", "feTile", "feConvolveMatrix", "feComponentTransfer" }) |n| if (std.mem.eql(u8, n, name)) return .lacks;
    return .ours;
}

/// Reads at most `out.len` numbers.
pub fn numbers(s: []const u8, out: []f32) usize {
    var r: draw.pen.Reader = .{ .d = s };
    for (out, 0..) |*v, i| v.* = r.number() catch return i;
    return out.len;
}

/// A length with its unit, in pixels. `of` is what 100 % is. Null for what is none.
pub fn lengthOf(s: []const u8, of: f32) ?f32 {
    var r: draw.pen.Reader = .{ .d = s };
    const v = r.number() catch return null;
    const unit = std.mem.trim(u8, r.d[r.i..], space);
    if (unit.len == 0 or std.mem.eql(u8, unit, "px")) return v;
    if (unit[0] == '%') return v * of / 100;
    const known = .{ .{ "pt", 4.0 / 3.0 }, .{ "pc", 16.0 }, .{ "mm", 96.0 / 25.4 }, .{ "cm", 96.0 / 2.54 }, .{ "in", 96.0 }, .{ "em", 16.0 }, .{ "rem", 16.0 }, .{ "ex", 8.0 } };
    inline for (known) |k| if (std.mem.eql(u8, unit, k[0])) return v * k[1];
    return v;
}

/// From 0 to 1: a number, or so many of a hundred.
pub fn part(s: []const u8) ?f32 {
    return std.math.clamp(lengthOf(s, 1) orelse return null, 0, 1);
}

/// What `transform` says: `translate(…) rotate(…)`, one after the other. A mistake ends it.
pub fn matrixOf(s: []const u8) Matrix {
    var m: Matrix = .{};
    var rest = s;
    while (std.mem.findScalar(u8, rest, '(')) |from| {
        const to = std.mem.findScalarPos(u8, rest, from, ')') orelse return m;
        const name = std.mem.trim(u8, rest[0..from], space ++ ",");
        var v: [6]f32 = undefined;
        const n = numbers(rest[from + 1 .. to], &v);
        rest = rest[to + 1 ..];
        if (n == 0) return m;
        const eql = std.mem.eql;
        if (eql(u8, name, "matrix") and n == 6) {
            m = m.of(.{ .a = v[0], .b = v[1], .c = v[2], .d = v[3], .e = v[4], .f = v[5] });
        } else if (eql(u8, name, "translate")) {
            m = m.of(.{ .e = v[0], .f = if (n > 1) v[1] else 0 });
        } else if (eql(u8, name, "scale")) {
            m = m.of(.{ .a = v[0], .d = if (n > 1) v[1] else v[0] });
        } else if (eql(u8, name, "rotate")) {
            const t = std.math.degreesToRadians(@as(f64, v[0]));
            const x: f64 = if (n > 2) v[1] else 0;
            const y: f64 = if (n > 2) v[2] else 0;
            m = m.of(.{ .e = x, .f = y }).of(.{ .a = @cos(t), .b = @sin(t), .c = -@sin(t), .d = @cos(t) }).of(.{ .e = -x, .f = -y });
        } else if (eql(u8, name, "skewX")) {
            m = m.of(.{ .c = @tan(std.math.degreesToRadians(@as(f64, v[0]))) });
        } else if (eql(u8, name, "skewY")) {
            m = m.of(.{ .b = @tan(std.math.degreesToRadians(@as(f64, v[0]))) });
        } else return m;
    }
    return m;
}

/// A colour, as SVG and CSS write it. Null for what is none, `currentColor` among them.
pub fn colorOf(raw: []const u8) ?Color {
    const s = std.mem.trim(u8, raw, space);
    if (s.len == 0) return null;
    if (s[0] == '#') {
        var v: [8]u8 = undefined;
        if (s.len - 1 > 8) return null;
        for (s[1..], 0..) |c, i| v[i] = std.fmt.charToDigit(c, 16) catch return null;
        return switch (s.len - 1) {
            3, 4 => .{ .r = byte(v[0] * 17), .g = byte(v[1] * 17), .b = byte(v[2] * 17), .a = if (s.len == 5) byte(v[3] * 17) else 1 },
            6, 8 => .{ .r = byte(v[0] * 16 + v[1]), .g = byte(v[2] * 16 + v[3]), .b = byte(v[4] * 16 + v[5]), .a = if (s.len == 9) byte(v[6] * 16 + v[7]) else 1 },
            else => null,
        };
    }
    if (std.mem.findScalar(u8, s, '(')) |from| {
        const to = std.mem.findScalarPos(u8, s, from, ')') orelse s.len;
        const hsl = std.ascii.startsWithIgnoreCase(s, "hsl");
        if (!hsl and !std.ascii.startsWithIgnoreCase(s, "rgb")) return null;
        var v: [4]f32 = .{ 0, 0, 0, 1 };
        var all = std.mem.tokenizeAny(u8, s[from + 1 .. to], space ++ ",/");
        var n: usize = 0;
        while (all.next()) |word| : (n += 1) {
            if (n == 4) return null;
            v[n] = if (n == 3) part(word) orelse return null else if (hsl and n == 0) @mod((lengthOf(word, 360) orelse return null) / 360, 1) else if (hsl) part(word) orelse return null else std.math.clamp((lengthOf(word, 255) orelse return null) / 255, 0, 1);
        }
        if (n < 3) return null;
        if (!hsl) return .{ .r = v[0], .g = v[1], .b = v[2], .a = v[3] };
        const k = v[1] * @min(v[2], 1 - v[2]);
        var out: [3]f32 = undefined;
        for (&out, [_]f32{ 0, 8, 4 }) |*o, shift| {
            const t = @mod(shift + v[0] * 12, 12);
            o.* = v[2] - k * std.math.clamp(@min(t - 3, 9 - t), -1, 1);
        }
        return .{ .r = out[0], .g = out[1], .b = out[2], .a = v[3] };
    }
    if (std.ascii.eqlIgnoreCase(s, "transparent")) return .transparent;
    var low: [24]u8 = undefined;
    if (s.len > low.len) return null;
    return .hex(named.get(std.ascii.lowerString(&low, s)) orelse return null);
}

fn byte(v: u8) f32 {
    return @as(f32, @floatFromInt(v)) / 255;
}

const named: std.StaticStringMap(u24) = .initComptime(.{
    .{ "aliceblue", 0xf0f8ff },         .{ "antiquewhite", 0xfaebd7 },         .{ "aqua", 0x00ffff },
    .{ "aquamarine", 0x7fffd4 },        .{ "azure", 0xf0ffff },                .{ "beige", 0xf5f5dc },
    .{ "bisque", 0xffe4c4 },            .{ "black", 0x000000 },                .{ "blanchedalmond", 0xffebcd },
    .{ "blue", 0x0000ff },              .{ "blueviolet", 0x8a2be2 },           .{ "brown", 0xa52a2a },
    .{ "burlywood", 0xdeb887 },         .{ "cadetblue", 0x5f9ea0 },            .{ "chartreuse", 0x7fff00 },
    .{ "chocolate", 0xd2691e },         .{ "coral", 0xff7f50 },                .{ "cornflowerblue", 0x6495ed },
    .{ "cornsilk", 0xfff8dc },          .{ "crimson", 0xdc143c },              .{ "cyan", 0x00ffff },
    .{ "darkblue", 0x00008b },          .{ "darkcyan", 0x008b8b },             .{ "darkgoldenrod", 0xb8860b },
    .{ "darkgray", 0xa9a9a9 },          .{ "darkgreen", 0x006400 },            .{ "darkgrey", 0xa9a9a9 },
    .{ "darkkhaki", 0xbdb76b },         .{ "darkmagenta", 0x8b008b },          .{ "darkolivegreen", 0x556b2f },
    .{ "darkorange", 0xff8c00 },        .{ "darkorchid", 0x9932cc },           .{ "darkred", 0x8b0000 },
    .{ "darksalmon", 0xe9967a },        .{ "darkseagreen", 0x8fbc8f },         .{ "darkslateblue", 0x483d8b },
    .{ "darkslategray", 0x2f4f4f },     .{ "darkslategrey", 0x2f4f4f },        .{ "darkturquoise", 0x00ced1 },
    .{ "darkviolet", 0x9400d3 },        .{ "deeppink", 0xff1493 },             .{ "deepskyblue", 0x00bfff },
    .{ "dimgray", 0x696969 },           .{ "dimgrey", 0x696969 },              .{ "dodgerblue", 0x1e90ff },
    .{ "firebrick", 0xb22222 },         .{ "floralwhite", 0xfffaf0 },          .{ "forestgreen", 0x228b22 },
    .{ "fuchsia", 0xff00ff },           .{ "gainsboro", 0xdcdcdc },            .{ "ghostwhite", 0xf8f8ff },
    .{ "gold", 0xffd700 },              .{ "goldenrod", 0xdaa520 },            .{ "gray", 0x808080 },
    .{ "green", 0x008000 },             .{ "greenyellow", 0xadff2f },          .{ "grey", 0x808080 },
    .{ "honeydew", 0xf0fff0 },          .{ "hotpink", 0xff69b4 },              .{ "indianred", 0xcd5c5c },
    .{ "indigo", 0x4b0082 },            .{ "ivory", 0xfffff0 },                .{ "khaki", 0xf0e68c },
    .{ "lavender", 0xe6e6fa },          .{ "lavenderblush", 0xfff0f5 },        .{ "lawngreen", 0x7cfc00 },
    .{ "lemonchiffon", 0xfffacd },      .{ "lightblue", 0xadd8e6 },            .{ "lightcoral", 0xf08080 },
    .{ "lightcyan", 0xe0ffff },         .{ "lightgoldenrodyellow", 0xfafad2 }, .{ "lightgray", 0xd3d3d3 },
    .{ "lightgreen", 0x90ee90 },        .{ "lightgrey", 0xd3d3d3 },            .{ "lightpink", 0xffb6c1 },
    .{ "lightsalmon", 0xffa07a },       .{ "lightseagreen", 0x20b2aa },        .{ "lightskyblue", 0x87cefa },
    .{ "lightslategray", 0x778899 },    .{ "lightslategrey", 0x778899 },       .{ "lightsteelblue", 0xb0c4de },
    .{ "lightyellow", 0xffffe0 },       .{ "lime", 0x00ff00 },                 .{ "limegreen", 0x32cd32 },
    .{ "linen", 0xfaf0e6 },             .{ "magenta", 0xff00ff },              .{ "maroon", 0x800000 },
    .{ "mediumaquamarine", 0x66cdaa },  .{ "mediumblue", 0x0000cd },           .{ "mediumorchid", 0xba55d3 },
    .{ "mediumpurple", 0x9370db },      .{ "mediumseagreen", 0x3cb371 },       .{ "mediumslateblue", 0x7b68ee },
    .{ "mediumspringgreen", 0x00fa9a }, .{ "mediumturquoise", 0x48d1cc },      .{ "mediumvioletred", 0xc71585 },
    .{ "midnightblue", 0x191970 },      .{ "mintcream", 0xf5fffa },            .{ "mistyrose", 0xffe4e1 },
    .{ "moccasin", 0xffe4b5 },          .{ "navajowhite", 0xffdead },          .{ "navy", 0x000080 },
    .{ "oldlace", 0xfdf5e6 },           .{ "olive", 0x808000 },                .{ "olivedrab", 0x6b8e23 },
    .{ "orange", 0xffa500 },            .{ "orangered", 0xff4500 },            .{ "orchid", 0xda70d6 },
    .{ "palegoldenrod", 0xeee8aa },     .{ "palegreen", 0x98fb98 },            .{ "paleturquoise", 0xafeeee },
    .{ "palevioletred", 0xdb7093 },     .{ "papayawhip", 0xffefd5 },           .{ "peachpuff", 0xffdab9 },
    .{ "peru", 0xcd853f },              .{ "pink", 0xffc0cb },                 .{ "plum", 0xdda0dd },
    .{ "powderblue", 0xb0e0e6 },        .{ "purple", 0x800080 },               .{ "rebeccapurple", 0x663399 },
    .{ "red", 0xff0000 },               .{ "rosybrown", 0xbc8f8f },            .{ "royalblue", 0x4169e1 },
    .{ "saddlebrown", 0x8b4513 },       .{ "salmon", 0xfa8072 },               .{ "sandybrown", 0xf4a460 },
    .{ "seagreen", 0x2e8b57 },          .{ "seashell", 0xfff5ee },             .{ "sienna", 0xa0522d },
    .{ "silver", 0xc0c0c0 },            .{ "skyblue", 0x87ceeb },              .{ "slateblue", 0x6a5acd },
    .{ "slategray", 0x708090 },         .{ "slategrey", 0x708090 },            .{ "snow", 0xfffafa },
    .{ "springgreen", 0x00ff7f },       .{ "steelblue", 0x4682b4 },            .{ "tan", 0xd2b48c },
    .{ "teal", 0x008080 },              .{ "thistle", 0xd8bfd8 },              .{ "tomato", 0xff6347 },
    .{ "turquoise", 0x40e0d0 },         .{ "violet", 0xee82ee },               .{ "wheat", 0xf5deb3 },
    .{ "white", 0xffffff },             .{ "whitesmoke", 0xf5f5f5 },           .{ "yellow", 0xffff00 },
    .{ "yellowgreen", 0x9acd32 },
});

const testing = std.testing;

test "a file's tree, its rules, and the last word" {
    var d: Drawing = try .read(testing.allocator,
        \\<?xml version="1.0"?>
        \\<!DOCTYPE svg [<!ENTITY st "fill:#010203;stroke:none">]>
        \\<svg xmlns="http://www.w3.org/2000/svg" width="22" height="22pt">
        \\ <metadata><rdf:RDF><path d="no"/></rdf:RDF></metadata>
        \\ <defs><style type="text/css"><![CDATA[/* x */ .A, .B { color:#fff; } .B{fill:red !important}]]></style></defs>
        \\ <svg:g id="one" fill="blue" class=" B  c"><path id="two" style="&st;" fill="green" d="M0 0"/><sodipodi:guide/></svg:g>
        \\ <circle r="3"/>
        \\</svg>trailing
    );
    defer d.deinit();
    const g = d.ids.get("one").?;
    const p = d.target(" url( '#two' ) ").?;
    try testing.expectEqual(g + 1, p);
    try testing.expectEqual(g + 3, d.nodes[g].end);
    try testing.expectEqual(Tag.circle, d.nodes[d.nodes[g].end].tag);
    try testing.expectEqualStrings("red", d.get(g, .fill).?);
    try testing.expectEqualStrings("#fff", d.get(g, .color).?);
    try testing.expectEqualStrings("#010203", d.get(p, .fill).?);
    try testing.expect(d.inClass(g, "c") and !d.inClass(g, "A"));
    try testing.expectApproxEqAbs(@as(f32, 22.0 * 4.0 / 3.0), d.size[1], 1e-4);
    try testing.expectEqual(d.size[1], d.view[3]);
    try testing.expect(!d.lacks);
}

test "sizes: from the view alone, from one side, in hundredths, or none" {
    for ([_]struct { []const u8, [2]f32 }{
        .{ "<svg viewBox='0 0 16 8'/>", .{ 16, 8 } },
        .{ "<svg viewBox='0 0 16 8' width='32'/>", .{ 32, 16 } },
        .{ "<svg viewBox='0,0,16,8' width='100%' height='100%'/>", .{ 16, 8 } },
        .{ "<svg viewBox='1 2 3' width='5' height='6'/>", .{ 5, 6 } },
        .{ "<svg/>", .{ 100, 100 } },
    }) |c| {
        var d: Drawing = try .read(testing.allocator, c[0]);
        defer d.deinit();
        try testing.expectEqual(c[1], d.size);
    }
    try testing.expectError(error.NotSvg, Drawing.read(testing.allocator, "<html><svg/></html>"));
    try testing.expectError(error.NotSvg, Drawing.read(testing.allocator, ""));
    try testing.expectError(error.NotSvg, Drawing.read(testing.allocator, "<svg viewBox='0 0 1e9 1'/>"));
}

test "colours, lengths and turns" {
    try testing.expectEqual(Color.hex(0xff8800), colorOf("#f80").?);
    try testing.expectEqual(Color.hex(0x102030), colorOf(" #102030 ").?);
    try testing.expectApproxEqAbs(0.2, colorOf("#00000033").?.a, 1e-4);
    try testing.expectEqual(Color.hex(0xff0000), colorOf("rgb(100%, 0%, 0%)").?);
    try testing.expectApproxEqAbs(0.5, colorOf("rgba(1 2 3 / 50%)").?.a, 1e-4);
    try testing.expectApproxEqAbs(1, colorOf("hsl(120, 100%, 50%)").?.g, 1e-4);
    try testing.expectApproxEqAbs(0, colorOf("hsl(120, 100%, 50%)").?.r, 1e-4);
    try testing.expectEqual(Color.hex(0x663399), colorOf("RebeccaPurple").?);
    for ([_][]const u8{ "", "#12", "#ggg", "currentColor", "none", "rgb(1)", "nosuchcolour", "url(#a)" }) |s| try testing.expectEqual(null, colorOf(s));
    try testing.expectApproxEqAbs(96, lengthOf("25.4mm", 0).?, 1e-3);
    try testing.expectEqual(5, lengthOf("50%", 10).?);
    const q = matrixOf("translate(10,20) rotate(90 1 1) scale(2)").at(.{ 1, 0 });
    try testing.expectApproxEqAbs(12, q[0], 1e-5);
    try testing.expectApproxEqAbs(22, q[1], 1e-5);
}

test "a packed file is read, and one that is broken isn't" {
    var out: std.Io.Writer.Allocating = try .initCapacity(testing.allocator, 64);
    defer out.deinit();
    var window: [std.compress.flate.max_window_len]u8 = undefined;
    var c: std.compress.flate.Compress = try .init(&out.writer, &window, .gzip, .default);
    try c.writer.writeAll("<svg width='7' height='9'><g/></svg>");
    try c.finish();
    var d: Drawing = try .read(testing.allocator, out.written());
    defer d.deinit();
    try testing.expectEqual([2]f32{ 7, 9 }, d.size);
    try testing.expectError(error.NotSvg, Drawing.read(testing.allocator, out.written()[0..20]));
}

test "names for text and rules that are read again and again end it" {
    const gpa = testing.allocator;
    var all: std.ArrayList(u8) = .empty;
    defer all.deinit(gpa);
    // Many names, the one that is used the last of them, and used often.
    try all.appendSlice(gpa, "<!DOCTYPE svg [");
    for (0..4000) |_| try all.appendSlice(gpa, "<!ENTITY b 'b'>");
    try all.appendSlice(gpa, "<!ENTITY a 'e'>]><svg viewBox='0 0 1 1'><g class='");
    for (0..4000) |_| try all.appendSlice(gpa, "&a;");
    try all.appendSlice(gpa, "'/></svg>");
    try testing.expectError(error.TooMuch, Drawing.read(gpa, all.items));
    // One long piece of text with a name, in many places.
    all.clearRetainingCapacity();
    try all.appendSlice(gpa, "<!DOCTYPE svg [<!ENTITY a '");
    try all.appendNTimes(gpa, 'x', 20_000);
    try all.appendSlice(gpa, "'>]><svg viewBox='0 0 1 1'>");
    for (0..2000) |_| try all.appendSlice(gpa, "<g id='&a;'/>");
    try all.appendSlice(gpa, "</svg>");
    try testing.expectError(error.TooMuch, Drawing.read(gpa, all.items));
    // One long rule with a thousand names.
    all.clearRetainingCapacity();
    try all.appendSlice(gpa, "<svg viewBox='0 0 1 1'><style>.a");
    for (0..1000) |_| try all.appendSlice(gpa, ",.a");
    try all.appendSlice(gpa, "{");
    for (0..5000) |_| try all.appendSlice(gpa, ";q:q");
    try all.appendSlice(gpa, "}</style><g class='a'/></svg>");
    try testing.expectError(error.TooMuch, Drawing.read(gpa, all.items));
}

test "what is said twice about a thing is kept once, the last" {
    var d: Drawing = try .read(testing.allocator, "<svg viewBox='0 0 1 1'><style>.a{fill:red;fill:blue}</style><g class='a' fill='lime' style='fill:#123;fill:#456'><g/></g></svg>");
    defer d.deinit();
    try testing.expectEqualStrings("#456", d.get(2, .fill).?);
    try testing.expectEqual(@as(u32, 2), d.nodes[2].len);
    try testing.expectEqual(@as(u32, 2), d.nodes[3].up);
}

test "a file too deep, or cut anywhere, harms nothing" {
    var deep: std.ArrayList(u8) = .empty;
    defer deep.deinit(testing.allocator);
    for (0..most_deep + 1) |_| try deep.appendSlice(testing.allocator, "<svg><g>");
    try testing.expectError(error.TooMuch, Drawing.read(testing.allocator, deep.items));
    const whole = "<svg width='4' height='4'><style>.a{fill:red}</style><g class='a'><path d='M0 0'/></g></x></svg>";
    for (0..whole.len) |n| {
        var d = Drawing.read(testing.allocator, whole[0..n]) catch continue;
        d.deinit();
    }
}
