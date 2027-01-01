//! Shapes with curves: `Pen` draws one from code, `svg` from an SVG's own path data.
//!
//! The canvas fills and strokes straight lines, so a curve is cut into them. How finely depends on how big it is
//! drawn: a circle of 24 lines is round at 24 pixels and has corners at 240. So give the curve, not the lines, and
//! give it again when its size changes: `Pen` cuts it to within `Pen.off` of a logical pixel, whatever the size.

const std = @import("std");
const geom = @import("geom.zig");
const list_mod = @import("list.zig");
const Point = [2]f32;

/// Draws a shape into a `List`: `List.pen` starts one, `finish` adds it. Points are in the `view` box, as in
/// `List.path`. Add nothing else to the list in between.
pub const Pen = struct {
    list: *list_mod.List,
    rect: geom.Rect,
    view: Point,
    /// Where it is.
    at: Point = .{ 0, 0 },
    /// Where this contour began.
    start: Point = .{ 0, 0 },
    /// `at` hasn't been added yet: a contour begins there if a line follows.
    lifted: bool = true,
    /// How far a cut may be from its curve, in the view's units.
    slack: f32,
    points_start: u32,
    ends_start: u32,
    failed: bool = false,

    /// How far a line may be from the curve it stands for, in logical pixels: a 30th of a device pixel at 3x.
    pub const off = 0.01;
    /// The most lines a curve is cut into.
    const most_lines = 2048;

    /// `List.pen`.
    pub fn init(list: *list_mod.List, rect: geom.Rect, view: Point) Pen {
        const k = @max(@abs(rect.w / view[0]), @abs(rect.h / view[1]));
        return .{
            .list = list,
            .rect = rect,
            .view = view,
            .slack = if (k > 0 and k < 1e9) off / k else 1,
            .points_start = @intCast(list.points.items.len),
            .ends_start = @intCast(list.ends.items.len),
        };
    }

    /// Starts a contour at `p`.
    pub fn moveTo(pen: *Pen, p: Point) void {
        pen.end();
        // An SVG's "M1 1" alone draws nothing.
        pen.at = p;
        pen.start = p;
        pen.lifted = true;
    }

    /// A straight line to `p`.
    pub fn lineTo(pen: *Pen, p: Point) void {
        pen.down();
        pen.add(p);
    }

    /// A quadratic curve to `p`, pulled towards `by`.
    pub fn quadTo(pen: *Pen, by: Point, p: Point) void {
        pen.down();
        const a = pen.at;
        const bend = length(.{ a[0] - 2 * by[0] + p[0], a[1] - 2 * by[1] + p[1] });
        const n = lines(bend / (4 * pen.slack));
        for (1..n) |i| {
            const t = @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(n));
            pen.add(lerp(lerp(a, by, t), lerp(by, p, t), t));
        }
        pen.add(p);
    }

    /// A cubic curve to `p`: it leaves towards `by1` and arrives from `by2`.
    pub fn cubicTo(pen: *Pen, by1: Point, by2: Point, p: Point) void {
        pen.down();
        const a = pen.at;
        const bend = @max(length(.{ a[0] - 2 * by1[0] + by2[0], a[1] - 2 * by1[1] + by2[1] }), length(.{ by1[0] - 2 * by2[0] + p[0], by1[1] - 2 * by2[1] + p[1] }));
        const n = lines(0.75 * bend / pen.slack);
        for (1..n) |i| {
            const t = @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(n));
            const m = lerp(by1, by2, t);
            pen.add(lerp(lerp(lerp(a, by1, t), m, t), lerp(m, lerp(by2, p, t), t), t));
        }
        pen.add(p);
    }

    /// Part of an ellipse round `centre`, `radii` wide and high, turned by `turn`, from the angle `from` over
    /// `sweep`, all in radians and clockwise on the screen from the right. A line goes from where the pen is to its
    /// beginning, unless it was just lifted: then the contour starts there.
    pub fn arc(pen: *Pen, centre: Point, radii: Point, turn: f32, from: f32, sweep: f32) void {
        const e: Ellipse = .{ .centre = centre, .radii = radii, .cos = @cos(turn), .sin = @sin(turn) };
        const first = e.point(from);
        if (pen.lifted) pen.moveTo(first) else pen.add(first);
        pen.down();
        pen.around(&e, from, sweep, null);
    }

    /// A whole circle, or an ellipse, as a contour of its own.
    pub fn circle(pen: *Pen, centre: Point, radii: Point) void {
        pen.moveTo(.{ centre[0] + radii[0], centre[1] });
        pen.arc(centre, radii, 0, 0, 2 * std.math.pi);
        pen.close();
    }

    /// SVG's arc: an ellipse `radii` big, turned by `turn` radians, that goes from here to `p`; of the four ways
    /// that can be, the longer one round if `large`, and clockwise if `clockwise`. One too small to reach is made
    /// just big enough.
    pub fn arcTo(pen: *Pen, radii: Point, turn: f32, large: bool, clockwise: bool, p: Point) void {
        const a = pen.at;
        if (a[0] == p[0] and a[1] == p[1]) return;
        const e = Arc.through(a, radii, turn, large, clockwise, p) orelse return pen.lineTo(p);
        pen.down();
        pen.around(&.{ .centre = e.centre, .radii = e.radii, .cos = @cos(turn), .sin = @sin(turn) }, e.from, e.sweep, p);
    }

    /// A straight line back to where the contour began, which ends it. The next one begins there too, if it isn't
    /// moved.
    pub fn close(pen: *Pen) void {
        if (pen.lifted) return;
        if (pen.at[0] != pen.start[0] or pen.at[1] != pen.start[1]) pen.add(pen.start);
        pen.end();
        pen.at = pen.start;
        pen.lifted = true;
    }

    /// Adds the shape to the list. `style.closed` isn't needed: `close` does that for each contour.
    pub fn finish(pen: *Pen, style: list_mod.PathStyle) error{OutOfMemory}!void {
        pen.end();
        const l = pen.list;
        errdefer {
            l.points.shrinkRetainingCapacity(pen.points_start);
            l.ends.shrinkRetainingCapacity(pen.ends_start);
        }
        if (pen.failed) return error.OutOfMemory;
        const ends: u32 = @intCast(l.ends.items.len - pen.ends_start);
        if (ends == 0) return;
        try l.commands.append(l.gpa, .{ .path = .{
            .rect = pen.rect,
            .view = pen.view,
            .style = style,
            .points = .{ .start = pen.points_start, .len = pen.count() },
            .ends = .{ .start = pen.ends_start, .len = ends },
        } });
    }

    const Ellipse = struct {
        centre: Point,
        radii: Point,
        cos: f32,
        sin: f32,

        fn point(e: *const Ellipse, angle: f32) Point {
            return e.of(@cos(angle), @sin(angle));
        }
        fn of(e: *const Ellipse, c: f32, s: f32) Point {
            const x = e.radii[0] * c;
            const y = e.radii[1] * s;
            return .{ e.centre[0] + e.cos * x - e.sin * y, e.centre[1] + e.sin * x + e.cos * y };
        }
    };

    /// Along `e`; to `last` exactly, when it is known.
    fn around(pen: *Pen, e: *const Ellipse, from: f32, sweep: f32, last: ?Point) void {
        const r = @max(@abs(e.radii[0]), @abs(e.radii[1]));
        // A piece of the angle h strays from the circle by r(1 - cos(h / 2)), just under r * h² / 8.
        const n = lines(r * sweep * sweep / (8 * pen.slack));
        for (1..n) |i| pen.add(e.point(from + sweep * @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(n))));
        pen.add(last orelse e.point(from + sweep));
    }

    /// How many lines, for an error of `over` times what is allowed with one: it falls with the square.
    fn lines(over: f32) usize {
        if (!(over > 1)) return 1; // also NaN
        return @intFromFloat(@ceil(@min(@sqrt(over), most_lines)));
    }

    fn down(pen: *Pen) void {
        if (!pen.lifted) return;
        pen.lifted = false;
        pen.start = pen.at;
        pen.add(pen.at);
    }

    fn add(pen: *Pen, p: Point) void {
        pen.at = p;
        pen.list.points.append(pen.list.gpa, p) catch {
            pen.failed = true;
        };
    }

    fn count(pen: *const Pen) u32 {
        return @intCast(pen.list.points.items.len - pen.points_start);
    }

    /// Ends the contour there is, if there is one.
    fn end(pen: *Pen) void {
        if (pen.lifted) return;
        pen.lifted = true;
        pen.list.ends.append(pen.list.gpa, pen.count()) catch {
            pen.failed = true;
        };
    }
};

/// A part of an ellipse: where its middle is, where on it the part begins, and how far it goes, in radians.
pub const Arc = struct {
    /// The middle of the ellipse.
    centre: Point,
    /// Half its width and height, before it is turned.
    radii: Point,
    /// The angle it begins at, before it is turned.
    from: f32,
    /// How far it goes: clockwise on the screen if it is more than 0.
    sweep: f32,

    /// What SVG's arc from `a` to `p` is (`Pen.arcTo` says what the rest means). Null for a straight line.
    pub fn through(a: Point, radii: Point, turn: f32, large: bool, clockwise: bool, p: Point) ?Arc {
        var rx: f64 = @abs(radii[0]);
        var ry: f64 = @abs(radii[1]);
        if (!(rx > 0 and ry > 0)) return null;
        // SVG 1.1, appendix F.6.5: from two points to a centre and two angles.
        const c: f64 = @cos(@as(f64, turn));
        const s: f64 = @sin(@as(f64, turn));
        const hx = (@as(f64, a[0]) - p[0]) / 2;
        const hy = (@as(f64, a[1]) - p[1]) / 2;
        const x = c * hx + s * hy;
        const y = c * hy - s * hx;
        const need = x * x / (rx * rx) + y * y / (ry * ry);
        if (need > 1) {
            rx *= @sqrt(need);
            ry *= @sqrt(need);
        }
        const under = rx * rx * y * y + ry * ry * x * x;
        var k = @sqrt(@max(rx * rx * ry * ry - under, 0) / under);
        if (large == clockwise) k = -k;
        const cx = k * rx * y / ry;
        const cy = -k * ry * x / rx;
        const from = std.math.atan2((y - cy) / ry, (x - cx) / rx);
        var sweep = std.math.atan2((-y - cy) / ry, (-x - cx) / rx) - from;
        if (clockwise and sweep < 0) sweep += 2 * std.math.pi;
        if (!clockwise and sweep > 0) sweep -= 2 * std.math.pi;
        return .{
            .centre = .{ @floatCast(c * cx - s * cy + (@as(f64, a[0]) + p[0]) / 2), @floatCast(s * cx + c * cy + (@as(f64, a[1]) + p[1]) / 2) },
            .radii = .{ @floatCast(rx), @floatCast(ry) },
            .from = @floatCast(from),
            .sweep = @floatCast(sweep),
        };
    }
};

fn lerp(a: Point, b: Point, t: f32) Point {
    return .{ a[0] + (b[0] - a[0]) * t, a[1] + (b[1] - a[1]) * t };
}

fn length(p: Point) f32 {
    return @sqrt(p[0] * p[0] + p[1] * p[1]);
}

/// What an SVG's path data can be wrong with.
pub const SvgError = error{BadPath};

/// Draws `d`, what an SVG has in `<path d="…">`, with `pen`: a `Pen`, or anything with its functions. All of SVG 1.1's
/// commands. At the first mistake it stops with an error; what came before it is drawn, as SVG asks.
pub fn svg(pen: anytype, d: []const u8) SvgError!void {
    var r: Reader = .{ .d = d };
    var at: Point = .{ 0, 0 };
    var start = at;
    // The last curve's pull, for the smooth commands.
    var pull = at;
    var before: u8 = 0;
    var command = r.command() orelse return if (r.done()) {} else error.BadPath;
    if (command != 'M' and command != 'm') return error.BadPath;
    while (true) {
        // Lower case counts from where the pen is.
        const small = std.ascii.isLower(command);
        const from: Point = if (small) at else .{ 0, 0 };
        const kind = std.ascii.toUpper(command);
        switch (kind) {
            'M' => {
                at = try r.point(from);
                start = at;
                pen.moveTo(at);
            },
            'L' => {
                at = try r.point(from);
                pen.lineTo(at);
            },
            'H' => {
                at[0] = from[0] + try r.number();
                pen.lineTo(at);
            },
            'V' => {
                at[1] = from[1] + try r.number();
                pen.lineTo(at);
            },
            'Q', 'T' => {
                const smooth = before == 'Q' or before == 'T';
                const by: Point = if (kind == 'Q') try r.point(from) else if (smooth) .{ 2 * at[0] - pull[0], 2 * at[1] - pull[1] } else at;
                at = try r.point(from);
                pull = by;
                pen.quadTo(by, at);
            },
            'C', 'S' => {
                const smooth = before == 'C' or before == 'S';
                const by1: Point = if (kind == 'C') try r.point(from) else if (smooth) .{ 2 * at[0] - pull[0], 2 * at[1] - pull[1] } else at;
                const by2 = try r.point(from);
                at = try r.point(from);
                pull = by2;
                pen.cubicTo(by1, by2, at);
            },
            'A' => {
                const radii: Point = .{ try r.number(), try r.number() };
                const turn = try r.number() * (std.math.pi / 180.0);
                const large = try r.flag();
                const clockwise = try r.flag();
                at = try r.point(from);
                pen.arcTo(radii, turn, large, clockwise, at);
            },
            'Z' => {
                pen.close();
                at = start;
            },
            else => return error.BadPath,
        }
        before = kind;
        if (r.command()) |next| {
            command = next;
        } else {
            if (r.done()) return;
            // More numbers: the same again, but a line after a move.
            if (kind == 'Z') return error.BadPath;
            if (kind == 'M') command = if (small) 'l' else 'L';
        }
    }
}

/// Whether `d` is path data without a mistake. For a check while compiling: `comptime std.debug.assert(draw.svgOk(d));`.
pub fn svgOk(comptime d: []const u8) bool {
    @setEvalBranchQuota(2000 + d.len * 400);
    var none: struct {
        const Self = @This();
        fn moveTo(_: *Self, _: Point) void {}
        fn lineTo(_: *Self, _: Point) void {}
        fn quadTo(_: *Self, _: Point, _: Point) void {}
        fn cubicTo(_: *Self, _: Point, _: Point, _: Point) void {}
        fn arcTo(_: *Self, _: Point, _: f32, _: bool, _: bool, _: Point) void {}
        fn close(_: *Self) void {}
    } = .{};
    svg(&none, d) catch return false;
    return true;
}

/// Reads the numbers of an SVG's path data, and of its other lists: `points`, `viewBox`, what is in `matrix(…)`.
pub const Reader = struct {
    /// What is read.
    d: []const u8,
    /// How far it has been read.
    i: usize = 0,

    fn skip(r: *Reader) void {
        while (r.i < r.d.len) : (r.i += 1) switch (r.d[r.i]) {
            ' ', '\t', '\r', '\n', 0x0c, ',' => {},
            else => return,
        };
    }
    /// Whether nothing but spaces and commas is left.
    pub fn done(r: *Reader) bool {
        r.skip();
        return r.i == r.d.len;
    }
    fn command(r: *Reader) ?u8 {
        r.skip();
        if (r.i == r.d.len or !std.ascii.isAlphabetic(r.d[r.i])) return null;
        r.i += 1;
        return r.d[r.i - 1];
    }
    fn point(r: *Reader, from: Point) SvgError!Point {
        const x = try r.number();
        const y = try r.number();
        return .{ from[0] + x, from[1] + y };
    }
    /// A flag is one digit, which may touch what follows: "a1 1 0 01.5.5".
    fn flag(r: *Reader) SvgError!bool {
        r.skip();
        if (r.i == r.d.len or (r.d[r.i] != '0' and r.d[r.i] != '1')) return error.BadPath;
        r.i += 1;
        return r.d[r.i - 1] == '1';
    }
    /// The next number. It ends where it can't go on: "1.5.5-3" is three.
    pub fn number(r: *Reader) SvgError!f32 {
        r.skip();
        var i = r.i;
        const minus = i < r.d.len and r.d[i] == '-';
        if (i < r.d.len and (r.d[i] == '-' or r.d[i] == '+')) i += 1;
        var digits: f64 = 0;
        var seen = false;
        var power: i32 = 0;
        while (i < r.d.len and std.ascii.isDigit(r.d[i])) : (i += 1) {
            digits = digits * 10 + @as(f64, @floatFromInt(r.d[i] - '0'));
            seen = true;
        }
        if (i < r.d.len and r.d[i] == '.') {
            i += 1;
            while (i < r.d.len and std.ascii.isDigit(r.d[i])) : (i += 1) {
                digits = digits * 10 + @as(f64, @floatFromInt(r.d[i] - '0'));
                power -|= 1;
                seen = true;
            }
        }
        if (!seen) return error.BadPath;
        if (i < r.d.len and (r.d[i] == 'e' or r.d[i] == 'E')) {
            var j = i + 1;
            const down = j < r.d.len and r.d[j] == '-';
            if (j < r.d.len and (r.d[j] == '-' or r.d[j] == '+')) j += 1;
            var e: i32 = 0;
            const first = j;
            while (j < r.d.len and std.ascii.isDigit(r.d[j])) : (j += 1) e = e *| 10 +| (r.d[j] - '0');
            if (j > first) {
                power = if (down) power -| e else power +| e;
                i = j;
            }
        }
        r.i = i;
        // No screen needs more than ten billion.
        if (power != 0) digits *= std.math.pow(f64, 10, @floatFromInt(std.math.clamp(power, -300, 300)));
        const v: f32 = @floatCast(std.math.clamp(digits, 0, 1e10));
        return if (minus) -v else v;
    }
};

const testing = std.testing;

test "a circle stays round at every size, and costs only the lines it needs" {
    var l: list_mod.List = .init(testing.allocator);
    defer l.deinit();
    var before: usize = 0;
    for ([_]f32{ 14, 24, 240, 2400 }) |size| {
        l.reset();
        try l.svg(.{ .w = size, .h = size }, .{ 24, 24 }, "M12 3a9 9 0 1 0 0 18 9 9 0 1 0 0-18z", .{ .stroke = .white, .stroke_width = 1 });
        const p = l.commands.items[0].path;
        const points = l.points.items[p.points.start..][0..p.points.len];
        try testing.expectEqual(@as(u32, 1), p.ends.len);
        try testing.expectEqual(points[0], points[points.len - 1]);
        const k = size / 24;
        for (points[0 .. points.len - 1], points[1..]) |a, b| {
            for ([_]f32{ 0, 0.5 }) |t| {
                const at = lerp(a, b, t);
                const r = length(.{ at[0] - 12, at[1] - 12 });
                try testing.expectApproxEqAbs(9 * k, r * k, Pen.off * 1.05 + size * 1e-6);
            }
        }
        try testing.expect(points.len > before and @as(f32, @floatFromInt(points.len)) < 12 + 18 * @sqrt(size));
        before = points.len;
    }
}

test "curves are where their formulas say, and end exactly" {
    var l: list_mod.List = .init(testing.allocator);
    defer l.deinit();
    var pen = l.pen(.{ .w = 100, .h = 100 }, .{ 100, 100 });
    pen.moveTo(.{ 10, 80 });
    pen.cubicTo(.{ 40, 10 }, .{ 65, 10 }, .{ 95, 80 });
    pen.quadTo(.{ 50, 120 }, .{ 10, 80 });
    pen.close();
    pen.circle(.{ 50, 50 }, .{ 20, 10 });
    try pen.finish(.{ .fill = .white });
    const p = l.commands.items[0].path;
    try testing.expectEqual(@as(u32, 2), p.ends.len);
    var nearest: f32 = 100;
    // The cubic's middle.
    for (l.points.items) |at| nearest = @min(nearest, length(.{ at[0] - (10.0 + 3 * 40 + 3 * 65 + 95) / 8.0, at[1] - (80.0 + 30 + 30 + 80) / 8.0 }));
    try testing.expect(nearest < 1.5);
    const first = l.points.items[0..l.ends.items[0]];
    try testing.expectEqual([2]f32{ 10, 80 }, first[first.len - 1]);
    // No point twice in a row.
    for (first[0 .. first.len - 1], first[1..]) |a, b| try testing.expect(a[0] != b[0] or a[1] != b[1]);
}

/// Writes down what a path asks for.
const Told = struct {
    buf: [600]u8 = undefined,
    n: usize = 0,

    fn say(t: *Told, comptime fmt: []const u8, args: anytype) void {
        t.n += (std.fmt.bufPrint(t.buf[t.n..], fmt, args) catch unreachable).len;
    }
    pub fn moveTo(t: *Told, p: Point) void {
        t.say("M{d},{d} ", .{ p[0], p[1] });
    }
    pub fn lineTo(t: *Told, p: Point) void {
        t.say("L{d},{d} ", .{ p[0], p[1] });
    }
    pub fn quadTo(t: *Told, c: Point, p: Point) void {
        t.say("Q{d},{d},{d},{d} ", .{ c[0], c[1], p[0], p[1] });
    }
    pub fn cubicTo(t: *Told, a: Point, b: Point, p: Point) void {
        t.say("C{d},{d},{d},{d},{d},{d} ", .{ a[0], a[1], b[0], b[1], p[0], p[1] });
    }
    pub fn arcTo(t: *Told, r: Point, turn: f32, large: bool, clockwise: bool, p: Point) void {
        t.say("A{d},{d},{d},{d},{d},{d},{d} ", .{ r[0], r[1], @round(turn * 180 / std.math.pi), @intFromBool(large), @intFromBool(clockwise), p[0], p[1] });
    }
    pub fn close(t: *Told) void {
        t.say("Z ", .{});
    }
};

test "SVG path data is read as SVG says, however tightly it is written" {
    const Case = struct { []const u8, []const u8 };
    for ([_]Case{
        .{ "M2 6q0-2 2-2h5l2 3z", "M2,6 Q2,4,4,4 L9,4 L11,7 Z " },
        .{ "m1 2 3 4M5 6 7 8", "M1,2 L4,6 M5,6 L7,8 " },
        .{ "M.5.5-1.5e1,2E-1", "M0.5,0.5 L-15,0.2 " },
        .{ "M0 0c1 1 2 1 3 0s2-1 3 0S8 8 9 9", "M0,0 C1,1,2,1,3,0 C4,-1,5,-1,6,0 C7,1,8,8,9,9 " },
        .{ "M0 0Q1 2 2 0T4 0t2 0L9 9T10 10", "M0,0 Q1,2,2,0 Q3,-2,4,0 Q5,2,6,0 L9,9 Q9,9,10,10 " },
        .{ "M10 10a7.5 7.5 0 1 1-15 0 7.5 7.5 0 1115 0", "M10,10 A7.5,7.5,0,1,1,-5,10 A7.5,7.5,0,1,1,10,10 " },
        .{ "M5 5a2 3 45 01.5.5", "M5,5 A2,3,45,0,1,5.5,5.5 " },
        .{ " M 1 , 1\n H 5 v 4 h -4 Z l 1 1 ", "M1,1 L5,1 L5,5 L1,5 Z L2,2 " },
        .{ "", "" },
        .{ "  ", "" },
    }) |c| {
        var told: Told = .{};
        try svg(&told, c[0]);
        try testing.expectEqualStrings(c[1], told.buf[0..told.n]);
    }
    // What comes before a mistake is drawn.
    for ([_]Case{
        .{ "L1 1", "" },          .{ "M1", "" },                      .{ "M1 1L2", "M1,1 " }, .{ "M1 1x2", "M1,1 " },
        .{ "M1 1z2", "M1,1 Z " }, .{ "M1 1a2 2 0 2 1 3 3", "M1,1 " }, .{ "M1 1 .", "M1,1 " }, .{ "M1 1L--2 2", "M1,1 " },
        .{ "12 12", "" },
    }) |c| {
        var told: Told = .{};
        try testing.expectError(error.BadPath, svg(&told, c[0]));
        try testing.expectEqualStrings(c[1], told.buf[0..told.n]);
    }
    comptime std.debug.assert(svgOk("M2 6q0-2 2-2h5l2 3h9q2 0 2 2v9q0 2-2 2H4q-2 0-2-2z"));
    comptime std.debug.assert(!svgOk("M2 6q0-2 2-2h5l2"));
}

test "an arc goes the way it is asked to" {
    var l: list_mod.List = .init(testing.allocator);
    defer l.deinit();
    // From (10, 0) to (0, 10) round (0, 0) or (10, 10), the short way or the long.
    const Way = struct { flags: []const u8, centre: Point, middle: Point };
    const near = 10 * @sqrt(0.5);
    for ([_]Way{
        .{ .flags = "0 1", .centre = .{ 0, 0 }, .middle = .{ near, near } },
        .{ .flags = "1 0", .centre = .{ 0, 0 }, .middle = .{ -near, -near } },
        .{ .flags = "0 0", .centre = .{ 10, 10 }, .middle = .{ 10 - near, 10 - near } },
        .{ .flags = "1 1", .centre = .{ 10, 10 }, .middle = .{ 10 + near, 10 + near } },
    }) |w| {
        l.reset();
        var buf: [40]u8 = undefined;
        try l.svg(.{ .w = 24, .h = 24 }, .{ 24, 24 }, try std.fmt.bufPrint(&buf, "M10 0A10 10 0 {s} 0 10", .{w.flags}), .{ .stroke = .white });
        var nearest: f32 = 99;
        for (l.points.items) |p| {
            try testing.expectApproxEqAbs(@as(f32, 10), length(.{ p[0] - w.centre[0], p[1] - w.centre[1] }), 1e-3);
            nearest = @min(nearest, length(.{ p[0] - w.middle[0], p[1] - w.middle[1] }));
        }
        try testing.expect(nearest < 0.7);
        try testing.expectEqual(Point{ 0, 10 }, l.points.items[l.points.items.len - 1]);
    }
    // Too small to reach: as big as it must be, round the middle.
    l.reset();
    try l.svg(.{ .w = 24, .h = 24 }, .{ 24, 24 }, "M0 0a1 1 0 0 1 10 0", .{ .stroke = .white });
    for (l.points.items) |p| try testing.expectApproxEqAbs(@as(f32, 5), length(.{ p[0] - 5, p[1] }), 1e-3);
}

test "whatever the data, nothing trips, and out of memory leaves the list as it was" {
    var prng: std.Random.DefaultPrng = .init(5);
    const r = prng.random();
    var l: list_mod.List = .init(testing.allocator);
    defer l.deinit();
    const parts = [_][]const u8{ "M", "m", "L", "h", "V", "q", "T", "C", "s", "a", "A", "z", "0", "1", "-", ".", " ", ",", "9e9", "1e-30", "1e40", "24", "3.5", "\xff", "e" };
    for (0..4000) |_| {
        var buf: [80]u8 = undefined;
        var n: usize = 0;
        buf[0] = 'M';
        n = 1;
        for (0..r.uintLessThan(usize, 24)) |_| {
            const part = parts[r.uintLessThan(usize, parts.len)];
            if (n + part.len + 1 > buf.len) break;
            @memcpy(buf[n..][0..part.len], part);
            n += part.len;
            if (r.boolean()) {
                buf[n] = ' ';
                n += 1;
            }
        }
        l.reset();
        const size = r.float(f32) * 300;
        try l.svg(.{ .w = size, .h = if (r.boolean()) size else 0 }, .{ 24, 24 }, buf[0..n], .{ .stroke = .white, .stroke_width = 1 });
        for (l.commands.items) |c| {
            const ends = l.ends.items[c.path.ends.start..][0..c.path.ends.len];
            try testing.expectEqual(c.path.points.len, ends[ends.len - 1]);
        }
        try testing.expect(l.points.items.len < 200_000);
    }
    for (0..6) |allowed| {
        var failing: testing.FailingAllocator = .init(testing.allocator, .{ .fail_index = allowed });
        var small: list_mod.List = .init(failing.allocator());
        defer small.deinit();
        small.svg(.{ .w = 240, .h = 240 }, .{ 24, 24 }, "M12 3a9 9 0 1 0 0 18 9 9 0 1 0 0-18zM3 3h9", .{ .fill = .white }) catch {
            try testing.expectEqual(@as(usize, 0), small.commands.items.len);
            try testing.expectEqual(@as(usize, 0), small.points.items.len);
            continue;
        };
        try testing.expectEqual(@as(usize, 1), small.commands.items.len);
    }
}
