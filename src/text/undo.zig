//! Undo that forgets nothing: a tree of steps, not one line of them.
//!
//! In a line, typing after an undo throws away what was undone. Here it stays, as a branch beside the new
//! one, and `aim` leads from any state to any other. Undo and redo work as everybody knows them: back is
//! towards the start, on is the branch that was in use last.
//!
//! `UndoTree` keeps the steps and knows where the app is among them. It doesn't know what a step does: the
//! app takes it back or makes it again, and then says so. A step can be anything with `deinit(gpa)`: the
//! bytes an edit removed and put in, a stroke in a drawing, a setting and its old value.
//!
//! docs/concepts/undo.md shows how an app uses it.

const std = @import("std");
const Allocator = std.mem.Allocator;

/// Names a state: the one a step made, or the one everything began from. The same for as long as the tree
/// lives, and higher for what came later.
pub const Id = enum(u64) {
    /// The state before the first step, until that is forgotten (`UndoTree.start`).
    begin = 0,
    _,
};

/// A tree of `Step`s. `Step` has `pub fn deinit(*Step, Allocator) void`.
pub fn UndoTree(comptime Step: type) type {
    return struct {
        /// Older steps before newer ones, so a step's parent is always before it.
        nodes: std.ArrayList(Node) = .empty,
        /// Where the app is: the step that made the state it shows; 0 is the start.
        here: Place = 0,
        /// What `next` is for a step, for the start.
        start_next: Place = 0,
        /// The start's name: that of the last step forgotten there.
        start: Id = .begin,
        next_id: u64 = 1,
        /// What the steps hold, as `add` was told.
        bytes: usize = 0,
        /// The most they may hold. Over it, `add` forgets (see there).
        limit: usize = std.math.maxInt(usize),

        const Tree = @This();

        /// A step's place in `nodes`, counted from 1. 0: the start, or none.
        const Place = u32;

        const Node = struct {
            step: Step,
            id: Id,
            parent: Place,
            /// The branch redo takes from here: the one used last. 0: none.
            next: Place = 0,
            time: i64,
            cost: usize,
            /// Only in `forget`.
            sort: struct { head: Place = 0, newest: Place = 0, cost: usize = 0, gone: bool = false } = .{},
        };

        /// How to get to another state: undo `back` times, then redo `on` times.
        pub const Way = struct { back: usize, on: usize };

        /// A step and where it belongs, to show the tree.
        pub const Entry = struct {
            /// The state it made.
            id: Id,
            /// The state it was made in.
            from: Id,
            /// What `add` was told.
            time: i64,
            step: *const Step,
        };

        /// Frees every step.
        pub fn deinit(t: *Tree, gpa: Allocator) void {
            for (t.nodes.items) |*n| n.step.deinit(gpa);
            t.nodes.deinit(gpa);
            t.* = undefined;
        }

        /// Forgets every step. The state the app is in becomes the start, and keeps its name.
        pub fn clear(t: *Tree, gpa: Allocator) void {
            t.start = t.current();
            for (t.nodes.items) |*n| n.step.deinit(gpa);
            t.nodes.clearRetainingCapacity();
            t.here = 0;
            t.start_next = 0;
            t.bytes = 0;
        }

        /// Makes room for one more step. Ask before the app changes anything, so that `add` can't fail.
        pub fn reserve(t: *Tree, gpa: Allocator) Allocator.Error!void {
            // Places are 32 bits.
            if (t.nodes.items.len == std.math.maxInt(Place) - 1) return error.OutOfMemory;
            try t.nodes.ensureUnusedCapacity(gpa, 1);
        }

        /// A new step was done in the state the app is in: that is where it belongs, and the app is in the
        /// state it made now. What was undone before stays, as another branch. `reserve` made room for it.
        /// `cost` is the memory it holds, `time` whatever clock the app shows.
        ///
        /// Over `limit`, some are forgotten, until a quarter of it is free. First whole branches the app isn't
        /// in, those unused the longest before others. Then the oldest steps that led here. The newest one
        /// always stays, however big.
        pub fn add(t: *Tree, gpa: Allocator, step: Step, cost: usize, time: i64) Id {
            const id: Id = @fromBackingInt(t.next_id);
            t.next_id += 1;
            t.nodes.appendAssumeCapacity(.{ .step = step, .id = id, .parent = t.here, .time = time, .cost = cost });
            const at: Place = @intCast(t.nodes.items.len);
            t.nextOf(t.here).* = at;
            t.here = at;
            t.bytes += cost;
            if (t.bytes > t.limit) t.forget(gpa);
            return id;
        }

        /// Takes out the step that was added last, for more to be put into it: the next `add` gives it its
        /// name again. Null when the app isn't in the state it made.
        pub fn takeLast(t: *Tree) ?Step {
            if (t.here == 0 or t.here != t.nodes.items.len) return null;
            const n = t.nodes.pop().?;
            t.here = n.parent;
            t.nextOf(t.here).* = 0;
            t.next_id = @backingInt(n.id);
            t.bytes -= n.cost;
            return n.step;
        }

        /// The state the app is in.
        pub fn current(t: *const Tree) Id {
            return t.idOf(t.here);
        }

        /// The step to take back for an undo. Then call `wentBack`. Null at the start.
        pub fn undoStep(t: *const Tree) ?*Step {
            return if (t.here == 0) null else &t.nodes.items[t.here - 1].step;
        }

        /// The step `undoStep` gave was taken back.
        pub fn wentBack(t: *Tree) void {
            t.here = t.nodes.items[t.here - 1].parent;
        }

        /// The step to make again for a redo. Then call `wentOn`. Null at the end of a branch.
        pub fn redoStep(t: *const Tree) ?*Step {
            const at = if (t.here == 0) t.start_next else t.nodes.items[t.here - 1].next;
            return if (at == 0) null else &t.nodes.items[at - 1].step;
        }

        /// The step `redoStep` gave was made again.
        pub fn wentOn(t: *Tree) void {
            t.here = t.nextOf(t.here).*;
        }

        /// The state made `n` steps later in time than this one, or earlier when it is below 0, whatever branch
        /// it is on: Vim's `g+` and `g-`. It ends at the oldest and at the newest.
        pub fn inTime(t: *const Tree, n: i64) Id {
            const to = std.math.clamp(@as(i64, t.here) +| n, 0, @as(i64, @intCast(t.nodes.items.len)));
            return t.idOf(@intCast(to));
        }

        /// Points redo at another state, on whatever branch, and says how to get there with the app's own undo and
        /// redo. When it stops halfway it is in some state on the way, as good as any. Null: it is forgotten.
        pub fn aim(t: *Tree, to: Id) ?Way {
            var way: Way = .{ .back = 0, .on = 0 };
            // Where the two meet: parents come before their children, so the later one goes up.
            var a = t.here;
            var b = t.find(to) orelse return null;
            while (a != b) {
                if (a > b) {
                    a = t.nodes.items[a - 1].parent;
                    way.back += 1;
                } else {
                    const up = t.nodes.items[b - 1].parent;
                    t.nextOf(up).* = b;
                    b = up;
                    way.on += 1;
                }
            }
            return way;
        }

        /// How many steps there are, on all branches.
        pub fn count(t: *const Tree) usize {
            return t.nodes.items.len;
        }

        /// Step `i`, the oldest first.
        pub fn entry(t: *const Tree, i: usize) Entry {
            const n = &t.nodes.items[i];
            return .{ .id = n.id, .from = t.idOf(n.parent), .time = n.time, .step = &n.step };
        }

        fn idOf(t: *const Tree, p: Place) Id {
            return if (p == 0) t.start else t.nodes.items[p - 1].id;
        }

        fn nextOf(t: *Tree, p: Place) *Place {
            return if (p == 0) &t.start_next else &t.nodes.items[p - 1].next;
        }

        fn find(t: *const Tree, id: Id) ?Place {
            if (id == t.start) return 0;
            const i = std.sort.binarySearch(Node, t.nodes.items, id, struct {
                fn order(want: Id, n: Node) std.math.Order {
                    return std.math.order(@backingInt(want), @backingInt(n.id));
                }
            }.order) orelse return null;
            return @intCast(i + 1);
        }

        /// See `add`. A few passes over all steps; a quarter is freed, so it is rare.
        fn forget(t: *Tree, gpa: Allocator) void {
            const goal = t.limit / 4 * 3;
            const nodes = t.nodes.items;
            const line = std.math.maxInt(Place);
            for (nodes, 1..) |*n, p| n.sort = .{ .newest = @intCast(p), .cost = n.cost };
            // The line the app is in: back to the start, and on where redo goes.
            var p = t.here;
            while (p != 0) : (p = nodes[p - 1].parent) nodes[p - 1].sort.head = line;
            p = t.nextOf(t.here).*;
            while (p != 0) : (p = nodes[p - 1].next) nodes[p - 1].sort.head = line;
            // Each branch beside it: what it holds, and its newest step.
            var i = nodes.len;
            while (i > 0) {
                i -= 1;
                const n = &nodes[i];
                if (n.sort.head == line or n.parent == 0) continue;
                const up = &nodes[n.parent - 1].sort;
                if (up.head == line) continue;
                up.newest = @max(up.newest, n.sort.newest);
                up.cost += n.sort.cost;
            }
            for (nodes, 1..) |*n, at| if (n.sort.head != line) {
                const up = if (n.parent == 0) line else nodes[n.parent - 1].sort.head;
                n.sort.head = if (up == line) @intCast(at) else up;
            };
            // Oldest first: a branch goes when its newest step is reached.
            for (nodes, 1..) |*n, at| {
                if (t.bytes <= goal) break;
                if (n.sort.head == line) continue;
                const head = &nodes[n.sort.head - 1].sort;
                if (head.newest != at) continue;
                head.gone = true;
                t.bytes -= head.cost;
            }
            for (nodes) |*n| if (n.sort.head != line and nodes[n.sort.head - 1].sort.gone) {
                n.sort.gone = true;
            };
            // Where `aim` pointed redo at one of them and the app went another way, redo leads that way now.
            p = t.here;
            while (p != 0) {
                const up = nodes[p - 1].parent;
                const next = t.nextOf(up);
                if (nodes[next.* - 1].sort.gone) next.* = p;
                p = up;
            }
            // Then the start moves on.
            for (nodes, 1..) |*n, at| {
                if (t.bytes <= goal or at >= t.here) break;
                if (n.sort.head != line) continue;
                n.sort.gone = true;
                t.bytes -= n.cost;
                t.start = n.id;
                t.start_next = n.next;
            }
            // Close the gaps: first everyone's new place, then who points where, then the move.
            var to: Place = 0;
            for (nodes) |*n| {
                if (!n.sort.gone) to += 1;
                n.sort.newest = if (n.sort.gone) 0 else to;
            }
            const placed = struct {
                fn of(all: []const Node, was: Place) Place {
                    return if (was == 0) 0 else all[was - 1].sort.newest;
                }
            }.of;
            for (nodes) |*n| {
                n.parent = placed(nodes, n.parent);
                n.next = placed(nodes, n.next);
            }
            t.here = placed(nodes, t.here);
            t.start_next = placed(nodes, t.start_next);
            var kept: usize = 0;
            for (nodes) |*n| {
                if (n.sort.gone) {
                    n.step.deinit(gpa);
                } else {
                    nodes[kept] = n.*;
                    kept += 1;
                }
            }
            t.nodes.shrinkRetainingCapacity(kept);
        }
    };
}

const testing = std.testing;

/// A letter put at the end of a text: the state is the text, so every state says how it came to be.
const Letter = struct {
    c: u8,
    /// Something to free, so that a step forgotten twice or never is found.
    held: *u8,

    pub fn deinit(l: *Letter, gpa: Allocator) void {
        gpa.destroy(l.held);
    }
};

const Text = struct {
    tree: UndoTree(Letter) = .{},
    words: std.ArrayList(u8) = .empty,
    time: i64 = 0,

    fn deinit(x: *Text) void {
        x.tree.deinit(testing.allocator);
        x.words.deinit(testing.allocator);
    }
    fn put(x: *Text, c: u8, cost: usize) !Id {
        const gpa = testing.allocator;
        try x.tree.reserve(gpa);
        try x.words.append(gpa, c);
        x.time += 1;
        return x.tree.add(gpa, .{ .c = c, .held = try gpa.create(u8) }, cost, x.time);
    }
    fn type_(x: *Text, s: []const u8) !Id {
        for (s) |c| _ = try x.put(c, 1);
        return x.tree.current();
    }
    fn undo(x: *Text) !bool {
        const s = x.tree.undoStep() orelse return false;
        try testing.expectEqual(s.c, x.words.pop());
        x.tree.wentBack();
        return true;
    }
    fn redo(x: *Text) !bool {
        const s = x.tree.redoStep() orelse return false;
        try x.words.append(testing.allocator, s.c);
        x.tree.wentOn();
        return true;
    }
    fn go(x: *Text, to: Id) !bool {
        const way = x.tree.aim(to) orelse return false;
        for (0..way.back) |_| try testing.expect(try x.undo());
        for (0..way.on) |_| try testing.expect(try x.redo());
        try testing.expectEqual(to, x.tree.current());
        return true;
    }
    fn is(x: *Text, want: []const u8) !void {
        try testing.expectEqualStrings(want, x.words.items);
    }
};

test "undo tree: what was undone stays when something new is done" {
    var x: Text = .{};
    defer x.deinit();
    const abc = try x.type_("abc");
    try testing.expect(try x.undo() and try x.undo());
    const ax = try x.type_("x");
    try x.is("ax");
    // Redo has nothing after what is new, as everywhere.
    try testing.expect(!try x.redo());
    // But the other branch is there.
    try testing.expect(try x.go(abc));
    try x.is("abc");
    try testing.expectEqual(abc, x.tree.current());
    try testing.expect(!try x.redo());
    try testing.expect(try x.go(ax));
    try x.is("ax");
    try testing.expect(try x.go(.begin));
    try x.is("");
    try testing.expect(!try x.undo());
    // Going back to the start, redo leads where it came from.
    try testing.expect(try x.redo() and try x.redo());
    try x.is("ax");
}

test "undo tree: redo takes the branch used last" {
    var x: Text = .{};
    defer x.deinit();
    const ab = try x.type_("ab");
    _ = try x.undo();
    _ = try x.type_("c");
    _ = try x.undo();
    _ = try x.redo();
    try x.is("ac");
    _ = try x.go(ab);
    _ = try x.undo();
    _ = try x.redo();
    try x.is("ab");
}

test "undo tree: through time, over every branch" {
    var x: Text = .{};
    defer x.deinit();
    _ = try x.type_("ab");
    _ = try x.undo();
    _ = try x.type_("cd");
    const seen = [_][]const u8{ "acd", "ac", "ab", "a", "", "" };
    for (seen) |s| {
        try x.is(s);
        _ = try x.go(x.tree.inTime(-1));
    }
    _ = try x.go(x.tree.inTime(2));
    try x.is("ab");
    _ = try x.go(x.tree.inTime(std.math.maxInt(i64)));
    try x.is("acd");
    _ = try x.go(x.tree.inTime(std.math.minInt(i64)));
    try x.is("");
}

test "undo tree: the last step can be gone on with, one from before can't" {
    const gpa = testing.allocator;
    var x: Text = .{};
    defer x.deinit();
    const ab = try x.type_("ab");
    var b = x.tree.takeLast().?;
    try testing.expectEqual(1, x.tree.bytes);
    try x.tree.reserve(gpa);
    b.c = 'B';
    x.words.items[1] = 'B';
    try testing.expectEqual(ab, x.tree.add(gpa, b, 1, 9));
    try testing.expectEqual(9, x.tree.entry(1).time);
    _ = try x.undo();
    try testing.expectEqual(null, x.tree.takeLast());
    _ = try x.redo();
    try x.is("aB");
    _ = try x.undo();
    _ = try x.type_("c");
    _ = try x.go(ab);
    try testing.expectEqual(null, x.tree.takeLast());
}

test "undo tree: over its limit branches go before the way back, the longest unused first" {
    var x: Text = .{};
    defer x.deinit();
    x.tree.limit = 8;
    const ab = try x.type_("ab");
    _ = try x.undo();
    const ac = try x.type_("c");
    _ = try x.undo();
    _ = try x.type_("defgh");
    // Eight steps are kept: a, b, c and defgh.
    try testing.expectEqual(8, x.tree.count());
    _ = try x.type_("i");
    // Room for six: b and c went, and a, so that is the start now.
    try testing.expectEqual(6, x.tree.count());
    try testing.expectEqual(6, x.tree.bytes);
    try testing.expect(!try x.go(ab) and !try x.go(ac));
    try testing.expect(try x.go(x.tree.start));
    try x.is("a");
    _ = try x.go(x.tree.inTime(100));
    try x.is("adefghi");
    // The newest stays, however big; nothing is before it.
    _ = try x.put('!', 1000);
    try testing.expectEqual(1, x.tree.count());
    try testing.expect(try x.undo() and !try x.undo());
    try x.is("adefghi");
}

test "undo tree: aimed at a branch that is forgotten, redo leads where the app was last" {
    var x: Text = .{};
    defer x.deinit();
    x.tree.limit = 8;
    _ = try x.put('a', 1);
    const b = try x.put('b', 5);
    _ = try x.undo();
    const c = try x.put('c', 1);
    _ = try x.undo();
    // Newer than c, and it stays: redo must not take it for the branch used last.
    const e = try x.put('e', 1);
    _ = try x.go(c);
    // Nobody goes there, and there is no room for b after d.
    _ = x.tree.aim(b).?;
    const d = try x.put('d', 2);
    try testing.expect(x.tree.aim(b) == null);
    _ = try x.undo() and try x.undo();
    try x.is("a");
    try testing.expect(try x.redo());
    try x.is("ac");
    try testing.expect(try x.redo());
    try x.is("acd");
    try testing.expectEqual(d, x.tree.current());
    try testing.expect(try x.go(e));
}

test "undo tree: the same when the app went a part of the way" {
    var x: Text = .{};
    defer x.deinit();
    x.tree.limit = 8;
    _ = try x.put('a', 1);
    const b = try x.put('b', 5);
    _ = try x.undo();
    _ = try x.type_("cx");
    // Two back and one on, but it stops after one.
    _ = x.tree.aim(b).?;
    _ = try x.undo();
    _ = try x.put('d', 1);
    try testing.expect(x.tree.aim(b) == null);
    _ = try x.undo() and try x.undo();
    try x.is("a");
    try testing.expect(try x.redo());
    try x.is("ac");
    try testing.expect(try x.redo());
    try x.is("acd");
}

test "undo tree: forgetting everything keeps the state one is in" {
    var x: Text = .{};
    defer x.deinit();
    const abc = try x.type_("abc");
    x.tree.clear(testing.allocator);
    try testing.expectEqual(abc, x.tree.current());
    try testing.expect(!try x.undo() and !try x.redo());
    const d = try x.type_("d");
    try testing.expect(@backingInt(d) > @backingInt(abc));
    try testing.expect(try x.go(abc));
    try x.is("abc");
}

/// Every state ever made is written down; whatever is done, the tree's states must be those.
/// With `stray` it also aims at states and doesn't go there.
fn random(seed: u64, ops: usize, limit: usize, stray: bool) !void {
    const gpa = testing.allocator;
    var prng: std.Random.DefaultPrng = .init(seed);
    const rnd = prng.random();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var states: std.AutoArrayHashMapUnmanaged(Id, []const u8) = .empty;
    try states.put(arena.allocator(), .begin, "");
    var x: Text = .{};
    defer x.deinit();
    x.tree.limit = limit;
    for (0..ops) |_| {
        switch (rnd.uintLessThan(u8, if (stray) 12 else 10)) {
            0...3 => {
                const id = try x.put(rnd.intRangeAtMost(u8, 'a', 'z'), rnd.uintLessThan(usize, 20));
                try states.put(arena.allocator(), id, try arena.allocator().dupe(u8, x.words.items));
            },
            4, 5 => _ = try x.undo(),
            6 => _ = try x.redo(),
            7 => _ = try x.go(x.tree.inTime(rnd.intRangeAtMost(i64, -3, 3))),
            8, 9 => {
                const to = states.keys()[rnd.uintLessThan(usize, states.count())];
                const known = x.tree.find(to) != null;
                try testing.expectEqual(known, try x.go(to));
            },
            else => _ = x.tree.aim(states.keys()[rnd.uintLessThan(usize, states.count())]),
        }
        const t = &x.tree;
        try x.is(states.get(t.current()).?);
        var sum: usize = 0;
        for (t.nodes.items, 1..) |n, p| {
            sum += n.cost;
            try testing.expect(n.parent < p and (n.next == 0 or t.nodes.items[n.next - 1].parent == p));
            // Where a step was made, redo leads on.
            try testing.expect(t.nextOf(n.parent).* != 0);
            if (p > 1) try testing.expect(@backingInt(n.id) > @backingInt(t.nodes.items[p - 2].id));
        }
        try testing.expectEqual(sum, t.bytes);
        try testing.expect(t.start_next == 0 or t.nodes.items[t.start_next - 1].parent == 0);
        // Redo from the start leads through where one is, unless it was aimed elsewhere.
        if (stray) continue;
        var p: u32 = 0;
        while (p != t.here) p = t.nextOf(p).*;
    }
    // Whatever is still kept can still be reached.
    for (0..x.tree.count()) |i| {
        const id = x.tree.entry(i).id;
        try testing.expect(try x.go(id));
        try x.is(states.get(id).?);
    }
}

test "undo tree: random work against every state written down" {
    for (0..200) |seed| try random(seed, 150, std.math.maxInt(usize), false);
    for (0..200) |seed| try random(seed, 300, 200, false);
    try random(1, 6000, 5000, false);
    for (0..200) |seed| try random(seed, 300, 200, true);
}
