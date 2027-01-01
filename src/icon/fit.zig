//! Moves the long straight edges of an icon onto the lines between pixels.
//!
//! An icon drawn for 64 pixels and shown at 24 has its edges anywhere: a row of pixels half covered is a grey line, and the icon
//! looks soft. So first all of the icon is looked through for edges that run along the pixels, and then each strong one gets a
//! whole position, never more than half a pixel away or so. What lies between two of them is stretched with them, so nothing tears
//! and curves stay curves. An icon at the size it was drawn for has its edges there already: nothing moves.

const std = @import("std");

/// One way across the picture: from left to right, or from top to bottom.
pub const Axis = struct {
    gpa: std.mem.Allocator,
    edges: std.ArrayList(Edge) = .empty,
    rounds: std.ArrayList(Round) = .empty,
    knots: [most * 2]Knot = undefined,
    len: usize = 0,

    /// Where an edge is, in pixels, and how much of it there is: its length, less when it is faint.
    pub const Edge = struct {
        at: f32,
        weight: f32,
        /// The side of a large round: it stays, and what is straight moves beside it.
        stays: bool = false,
        /// Whether something begins here, going on, or ends. Neither when both are true of it.
        side: Side = .either,
    };
    /// What an edge is to the thing it belongs to.
    pub const Side = enum { either, begins, ends };
    /// From one side of something round to the other.
    pub const Round = struct { from: f32, to: f32, weight: f32 };
    const Knot = struct { from: f32, by: f32 };
    const most = 48;
    /// Nearer than this, two edges go together: one of them alone would close what is between them.
    const near = 0.8;

    /// Frees it.
    pub fn deinit(a: *Axis) void {
        a.edges.deinit(a.gpa);
        a.rounds.deinit(a.gpa);
    }

    /// Notes an edge.
    pub fn add(a: *Axis, at: f32, weight: f32, side: Side) error{OutOfMemory}!void {
        if (!(@abs(at) < 1e5) or !(weight > 0)) return;
        // A file made to be slow: what is here is enough.
        if (a.edges.items.len < 1 << 16) try a.edges.append(a.gpa, .{ .at = at, .weight = weight, .side = side });
    }

    /// Notes something round.
    pub fn round(a: *Axis, r: Round) error{OutOfMemory}!void {
        if (!(@abs(r.from) < 1e5) or !(@abs(r.to) < 1e5) or !(r.to > r.from) or !(r.weight > 0)) return;
        if (a.rounds.items.len < 4096) try a.rounds.append(a.gpa, r);
    }

    /// Where `v` goes.
    pub fn map(a: *const Axis, v: f32) f32 {
        const k = a.knots[0..a.len];
        if (k.len == 0) return v;
        if (v <= k[0].from) return v + k[0].by;
        for (k[0 .. k.len - 1], k[1..]) |p, q| if (v < q.from) return v + p.by + (q.by - p.by) * (v - p.from) / (q.from - p.from);
        return v + k[k.len - 1].by;
    }

    /// Decides, when everything is noted. `size` is how many pixels the picture has this way.
    pub fn solve(a: *Axis, size: f32) void {
        a.len = 0;
        const e = merged(a.edges.items);
        // The strong ones.
        var leads: [most]Edge = undefined;
        var many: usize = 0;
        const enough = @max(size * 0.05, 1.2);
        while (many < most) {
            var best: ?usize = null;
            for (e, 0..) |one, i| {
                if (one.weight < enough or (best != null and e[best.?].weight >= one.weight)) continue;
                if (!close(leads[0..many], one.at)) best = i;
            }
            leads[many] = e[best orelse break];
            many += 1;
        }
        if (many == 0) return;
        for (a.rounds.items) |r| if (r.to - r.from >= 0.55 * size) for ([_]f32{ r.from, r.to }) |at| {
            if (many == most or close(leads[0..many], at)) continue;
            leads[many] = .{ .at = at, .weight = r.weight, .stays = true };
            many += 1;
        };
        const l = leads[0..many];
        std.mem.sort(Edge, l, {}, before);
        var by: [most]f32 = undefined;
        // What is the same on both sides first, and alike. Then what is round between it, and the rest as it fits in.
        const paired = a.sides(l, by[0..l.len], size);
        if (!paired) {
            settle(l, by[0..l.len], null);
            for (l, by[0..l.len]) |one, b| a.put(one.at, b);
        }
        // What is in something round goes with it, so the large ones first.
        std.mem.sort(Round, a.rounds.items, {}, larger);
        for (a.rounds.items) |r| if (r.to - r.from < 0.55 * size) a.roll(r, size);
        if (paired) for (l, by[0..l.len]) |one, b| {
            if (b != alone) continue;
            const along = a.map(one.at) - one.at;
            const to = if (one.stays) along else @round(one.at + 0.5 * along) - one.at;
            if (a.takes(one.at, one.at, to)) a.put(one.at, to);
        };
    }

    /// Something round and small moves as a whole, or it would be an egg: to where a line between pixels is nearest to its middle,
    /// or half a pixel beside it.
    fn roll(a: *Axis, r: Round, size: f32) void {
        const middle = (r.from + r.to) / 2;
        const along = a.map(middle);
        const right = along > size / 2;
        const in = if (right) size - along else along;
        // The smallest thing around this middle is what turns to grey first. Up to two pixels wide, or about three, it is clearest
        // on the middle of a pixel.
        var least = r.to - r.from;
        for (a.rounds.items) |o| if (@abs(o.from + o.to - 2 * middle) < 0.1) {
            least = @min(least, o.to - o.from);
        };
        const to_in = if (least < 2 or (least >= 2.5 and least < 3.5)) @floor(in) + 0.5 else if (least < 6) @round(in) else @round(in * 2) / 2;
        const to = if (right) size - to_in else to_in;
        const by = to - middle;
        if (!a.takes(r.from, r.to, by)) return;
        // Two wheels of one width, left and right, go the same way in or out.
        if (@abs(2 * middle - size) > 0.2) for (a.rounds.items) |o| if (@abs(r.from + o.to - size) < 0.1 and @abs(r.to + o.from - size) < 0.1) {
            if (a.len + 4 > a.knots.len or !a.takes(o.from, o.to, -by)) break;
            a.put(o.from, -by);
            a.put(o.to, -by);
            break;
        };
        a.put(r.from, by);
        a.put(r.to, by);
    }

    fn larger(_: void, x: Round, y: Round) bool {
        return x.to - x.from > y.to - y.from;
    }

    fn before(_: void, x: Edge, y: Edge) bool {
        return x.at < y.at;
    }

    fn close(l: []const Edge, at: f32) bool {
        for (l) |one| if (@abs(one.at - at) < near) return true;
        return false;
    }

    /// Those at the same place are one.
    fn merged(e: []Edge) []Edge {
        std.mem.sort(Edge, e, {}, before);
        var n: usize = 0;
        for (e) |one| {
            if (n > 0 and one.at - e[n - 1].at < 0.06) {
                const all = e[n - 1].weight + one.weight;
                e[n - 1] = .{ .at = (e[n - 1].at * e[n - 1].weight + one.at * one.weight) / all, .weight = all, .side = if (e[n - 1].side == one.side) one.side else .either };
            } else {
                e[n] = one;
                n += 1;
            }
        }
        return e[0..n];
    }

    fn put(a: *Axis, at: f32, by: f32) void {
        if (a.len == a.knots.len) return;
        var i = a.len;
        while (i > 0 and a.knots[i - 1].from > at) : (i -= 1) a.knots[i] = a.knots[i - 1];
        a.knots[i] = .{ .from = at, .by = by };
        a.len += 1;
    }

    /// Whether everything from `from` to `to` can move by `by`, without what is beside it being pressed flat.
    fn takes(a: *const Axis, from: f32, to: f32, by: f32) bool {
        for (a.knots[0..a.len]) |k| {
            if (k.from > from - 0.05 and k.from < to + 0.05) return false;
            const gap = if (k.from < from) from - k.from else k.from - to;
            if (@abs(k.by - by) > 0.6 * gap) return false;
        }
        return a.len + 2 <= a.knots.len;
    }

    /// Places the edges that are on both sides alike, and marks the others with `alone`. False when most have no twin.
    fn sides(a: *Axis, l: []const Edge, by: []f32, size: f32) bool {
        var twin: [most]usize = undefined;
        var left: [most]Edge = undefined;
        var index: [most]usize = undefined;
        var pairs: usize = 0;
        var in_pairs: f32 = 0;
        var all: f32 = 0;
        @memset(by, alone);
        for (l, 0..) |one, i| {
            all += one.weight;
            for (l, 0..) |other, j| if (i != j and @abs(one.at + other.at - size) < 0.1 and one.stays == other.stays and @min(one.weight, other.weight) > 0.4 * @max(one.weight, other.weight)) {
                in_pairs += one.weight;
                if (one.at > other.at) continue;
                left[pairs] = one;
                index[pairs] = i;
                twin[pairs] = j;
                pairs += 1;
            };
        }
        if (pairs == 0 or in_pairs < 0.6 * all or uneven(l, size)) return false;
        var half: [most]f32 = undefined;
        settle(left[0..pairs], half[0..pairs], size / 2);
        for (index[0..pairs], twin[0..pairs], half[0..pairs]) |i, j, b| {
            by[i] = b;
            by[j] = -b;
            a.put(l[i].at, b);
            a.put(l[j].at, -b);
        }
        return true;
    }

    const alone = std.math.inf(f32);

    /// Whether a bar in the very middle can't be as wide there as others just like it: three in a row, 3 pixels each, in a picture
    /// of 24. Then they are to be alike, and the middle one is half a pixel beside the middle.
    fn uneven(l: []const Edge, size: f32) bool {
        for (l[0 .. l.len - 1], l[1..]) |a, b| {
            if (@abs(a.at + b.at - size) > 0.1 or a.side == .ends) continue;
            const wide = b.at - a.at;
            // Half a pixel more or less, and it can be as wide as it has to.
            if (wide > 6 or @abs(@mod(wide, 1) - 0.5) < 0.15 or @mod(@round(wide) - size, 2) == 0) return false;
            // A plus is nothing but this bar: all of it moves half a pixel, which nobody sees, where a bar twice as thick is seen.
            if (wide < 3.5 and l.len == 2) return true;
            for (l[0 .. l.len - 1], l[1..]) |c, d| if (c.at != a.at and c.side != .ends and @abs(d.at - c.at - wide) < 0.1) return true;
            return false;
        }
        return false;
    }

    /// Gives each edge its whole place. Something two and a half pixels wide may become two or three, all of its kind alike:
    /// whichever fits better.
    fn settle(l: []const Edge, by: []f32, half: ?f32) void {
        var least: f32 = std.math.inf(f32);
        var other: [most]f32 = undefined;
        for ([_]f32{ 0.5, 0.35, 0.65 }) |up| {
            const cost = place(l, other[0..l.len], half, up);
            if (cost >= least - 1e-4) continue;
            least = cost;
            @memcpy(by, other[0..l.len]);
        }
    }

    /// The way that moves the edges least, and keeps small distances that are the same the same; and what it costs. `half` is the
    /// middle of the picture when the other side does as this one, and no edge goes past it. A distance is rounded up when what is
    /// over a whole pixel and `up_from` make one.
    fn place(l: []const Edge, by: []f32, half: ?f32, up_from: f32) f32 {
        if (l.len == 0) return 0;
        var heavy: f32 = 0;
        for (l) |one| heavy = @max(heavy, one.weight);
        // For each edge, what the best way costs that takes it down, or up.
        var cost: [most][2]f32 = undefined;
        var came: [most][2]u1 = undefined;
        for (l, 0..) |one, i| for (0..2) |up| {
            const w = @sqrt(one.weight / heavy);
            const to = spot(one, up);
            var c = w * (to - one.at) * (to - one.at);
            // When it is as far either way, outwards: an icon shouldn't shrink.
            if (up == 1) c += 0.002 * w;
            if (half) |v| if (i == l.len - 1 and !one.stays) {
                // From here to its twin.
                const gap = 2 * (v - one.at);
                if (to > v - 0.5) c += 100;
                if (gap < 4) {
                    const off = 2 * (v - to) - @max(@floor(gap + up_from), 1);
                    c += 0.5 * @as(f32, if (one.side == .ends) 0.7 else 3) * w * off * off;
                }
            };
            if (i == 0) {
                cost[i][up] = c;
                came[i][up] = 0;
                continue;
            }
            const gap = one.at - l[i - 1].at;
            const loose = one.stays or l[i - 1].stays;
            const want = if (gap < 4 and !loose) @max(@floor(gap + up_from), 1) else gap;
            const both = @min(w, @sqrt(l[i - 1].weight / heavy));
            // How thick a thing is counts for more than how far it is to the next.
            const binds: f32 = if (l[i - 1].side == .ends and one.side == .begins) 0.7 else 3;
            cost[i][up] = std.math.inf(f32);
            for (0..2) |b| {
                const now = to - spot(l[i - 1], b);
                const all = cost[i - 1][b] + c + binds * both * (now - want) * (now - want) + @as(f32, if (now < @as(f32, if (loose) 0.4 else 1)) 100 else 0);
                if (all < cost[i][up]) {
                    cost[i][up] = all;
                    came[i][up] = @intCast(b);
                }
            }
        };
        var i = l.len - 1;
        var up: u1 = @intFromBool(cost[i][1] < cost[i][0]);
        // No way is good, as for one line in the middle of an even picture: then all stays as it is.
        const least = cost[i][up];
        const none = least >= 100;
        while (true) : (i -= 1) {
            by[i] = if (none) 0 else spot(l[i], up) - l[i].at;
            if (i == 0) break;
            up = came[i][up];
        }
        return if (none) 100 else least;
    }

    fn spot(e: Edge, up: usize) f32 {
        const down = @floor(e.at + 0.02);
        // One that is there already has nowhere else to go.
        return if (e.stays) e.at else if (@abs(e.at - down) < 0.02) down else down + @as(f32, @floatFromInt(up));
    }
};

const testing = std.testing;

fn fitted(edges: []const Axis.Edge, size: f32) !Axis {
    var a: Axis = .{ .gpa = testing.allocator };
    defer a.deinit();
    for (edges) |e| try a.add(e.at, e.weight, e.side);
    a.solve(size);
    return a;
}

test "an edge between two pixels goes to the nearer line, and one that is there stays" {
    const a = try fitted(&.{ .{ .at = 2, .weight = 9 }, .{ .at = 7.3, .weight = 9 }, .{ .at = 12.8, .weight = 9 } }, 16);
    try testing.expectApproxEqAbs(2, a.map(2), 1e-5);
    try testing.expectApproxEqAbs(7, a.map(7.3), 1e-5);
    try testing.expectApproxEqAbs(13, a.map(12.8), 1e-5);
    // What is between goes with both, and never back.
    var before: f32 = -5;
    for (0..400) |i| {
        const v = a.map(@as(f32, @floatFromInt(i)) / 20 - 1);
        try testing.expect(v > before);
        before = v;
    }
}

test "what is the same on both sides stays so" {
    const a = try fitted(&.{ .{ .at = 1.5, .weight = 9 }, .{ .at = 4.25, .weight = 5 }, .{ .at = 11.75, .weight = 5 }, .{ .at = 14.5, .weight = 9 } }, 16);
    try testing.expectApproxEqAbs(1, a.map(1.5), 1e-5);
    try testing.expectApproxEqAbs(15, a.map(14.5), 1e-5);
    for ([_]f32{ 0, 2, 3.7, 6 }) |v| try testing.expectApproxEqAbs(16 - a.map(v), a.map(16 - v), 1e-4);
}

test "a large round stays where it is, a small one moves as a whole" {
    var a: Axis = .{ .gpa = testing.allocator };
    defer a.deinit();
    try a.round(.{ .from = 1.4, .to = 22.4, .weight = 5 });
    try a.round(.{ .from = 4.5, .to = 8.5, .weight = 2 });
    try a.add(11.3, 6, .begins);
    try a.add(12.9, 6, .ends);
    a.solve(24);
    try testing.expectApproxEqAbs(1.4, a.map(1.4), 1e-5);
    try testing.expectApproxEqAbs(22.4, a.map(22.4), 1e-5);
    try testing.expectApproxEqAbs(11, a.map(11.3), 1e-5);
    try testing.expectApproxEqAbs(13, a.map(12.9), 1e-5);
    try testing.expectApproxEqAbs(4, a.map(8.5) - a.map(4.5), 1e-4);
}

test "a plus keeps its thin lines, half a pixel beside the middle" {
    for ([_]f32{ 16, 32 }) |size| {
        const half = size / 24;
        const a = try fitted(&.{ .{ .at = size / 2 - half, .weight = 9, .side = .begins }, .{ .at = size / 2 + half, .weight = 9, .side = .ends } }, size);
        try testing.expectApproxEqAbs(@round(2 * half), a.map(size / 2 + half) - a.map(size / 2 - half), 1e-4);
        try testing.expectApproxEqAbs(0.5, @abs(a.map(size / 2) - size / 2), 1e-4);
        try testing.expectApproxEqAbs(@abs(a.map(3) - 3), @abs(a.map(size - 3) - size + 3), 0.4);
    }
}

test "three squares of two and a half pixels become alike too" {
    for ([_][2]f32{ .{ 3.75, 16.25 }, .{ 2.5, 17.5 } }) |frame| {
        var a: Axis = .{ .gpa = testing.allocator };
        defer a.deinit();
        try a.add(frame[0], 15, .ends);
        try a.add(frame[1], 15, .begins);
        for ([_]f32{ 5, 8.75, 12.5 }) |at| {
            try a.add(at, 5, .begins);
            try a.add(at + 2.5, 5, .ends);
        }
        a.solve(20);
        for ([_]f32{ 5, 8.75, 12.5 }) |at| try testing.expectApproxEqAbs(2, a.map(at + 2.5) - a.map(at), 1e-4);
        try testing.expectApproxEqAbs(a.map(8.75) - a.map(7.5), a.map(12.5) - a.map(11.25), 1e-4);
    }
}

test "two wheels side by side look the same, with what is in them" {
    var a: Axis = .{ .gpa = testing.allocator };
    defer a.deinit();
    for ([_]f32{ 1.7, 0.8, 2.25 }) |r| for ([_]f32{ 6.75, 17.25 }) |at| try a.round(.{ .from = at - r, .to = at + r, .weight = r });
    try a.add(2, 9, .either);
    a.solve(24);
    for ([_]f32{ 4.5, 5.05, 5.95, 7.55, 8.45, 9 }) |v| try testing.expectApproxEqAbs(24 - a.map(v), a.map(24 - v), 1e-4);
    // The hole is small: on the middle of a pixel it is a dot, between two it would be four grey ones.
    try testing.expectApproxEqAbs(6.5, a.map(6.75), 1e-4);
}

test "a pair stays one beside something that has no twin" {
    const a = try fitted(&.{ .{ .at = 2.4, .weight = 9 }, .{ .at = 7.4, .weight = 3 }, .{ .at = 13.6, .weight = 9 } }, 16);
    try testing.expectApproxEqAbs(16 - a.map(2.4), a.map(13.6), 1e-5);
    try testing.expectApproxEqAbs(7, a.map(7.4), 1e-5);
}

test "three squares in a row are as wide as each other, and in the middle" {
    var a: Axis = .{ .gpa = testing.allocator };
    defer a.deinit();
    for ([_]f32{ 5.5, 10.5, 15.5 }) |at| {
        try a.add(at, 5, .begins);
        try a.add(at + 3, 5, .ends);
    }
    a.solve(24);
    for ([_]f32{ 5.5, 10.5, 15.5 }) |at| {
        try testing.expectApproxEqAbs(3, a.map(at + 3) - a.map(at), 1e-4);
        try testing.expectApproxEqAbs(0, @rem(a.map(at), 1), 1e-4);
    }
}

test "bars of one width stay so, and a thin line never closes" {
    var bars: Axis = .{ .gpa = testing.allocator };
    defer bars.deinit();
    for (0..4) |i| {
        const at = 1.3 + 2.5 * @as(f32, @floatFromInt(i));
        try bars.add(at, 4, .begins);
        try bars.add(at + 1.25, 4, .ends);
    }
    bars.solve(20);
    for (0..4) |i| {
        const at = 1.3 + 2.5 * @as(f32, @floatFromInt(i));
        try testing.expectApproxEqAbs(1, bars.map(at + 1.25) - bars.map(at), 1e-4);
    }
    const a = try fitted(&.{ .{ .at = 2.2, .weight = 9 }, .{ .at = 3.7, .weight = 9 }, .{ .at = 7.6, .weight = 9 }, .{ .at = 9.1, .weight = 9 } }, 24);
    try testing.expectApproxEqAbs(a.map(3.7) - a.map(2.2), a.map(9.1) - a.map(7.6), 1e-4);
    const thin = try fitted(&.{ .{ .at = 5.3, .weight = 9 }, .{ .at = 5.7, .weight = 8 } }, 24);
    try testing.expectApproxEqAbs(0.4, thin.map(5.7) - thin.map(5.3), 1e-4);
    try testing.expectApproxEqAbs(5, thin.map(5.3), 1e-4);
}
