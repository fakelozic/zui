//! Menus and tips: what is in them, how they answer the pointer and the keys, and how they look. The windows they
//! are shown in are the platform's (`zui.runner.Popups`).
//!
//! ```zig
//! const file = [_]ui.MenuItem{
//!     .{ .words = "Open", .hint = "Ctrl+O", .id = 1 },
//!     .line,
//!     .{ .words = "Sort by", .items = &sorts },
//! };
//! if (ui.menuButton("File", &file, .{})) |id| state.do(id);
//! if (ui.contextMenu("page", page, &file)) |id| state.do(id);
//! ```
//!
//! - `Item`: a row, a line between rows or a heading. A row with `items` of its own opens a menu beside it.
//! - `Open`: a menu that is open, with those that opened from it. A platform or a test tells it what the person does,
//!   shows its `levels` and reads its `result`.
//! - `Tip`: the words that come when the pointer rests on something (`Ui.tip`).
//!
//! **The pointer.** The row under it is lit. A row with a menu of its own opens it after a moment, or at once when
//! pressed. On the way over to that menu the pointer may cross other rows. A menu can also be used in one go: press,
//! drag to a row and let go there.
//!
//! **The keys.** Up and Down, Home and End, Enter or Space to pick, Right and Left into and out of a row's own menu, Escape
//! to go back. First letters go to the next row that starts with them, where the platform reads letters
//! (`run.Options.text`).

const std = @import("std");
const draw = @import("draw");
const text = @import("text");
const id_mod = @import("id.zig");
const theme_mod = @import("theme.zig");
const event_mod = @import("event.zig");
const scroll_mod = @import("scroll.zig");
const Ui = @import("ui.zig").Ui;
const hands_mod = @import("hands.zig");
const button_mod = @import("button.zig");
const state_mod = @import("state.zig");
const joined_mod = @import("joined.zig");

const Id = id_mod.Id;
const Theme = theme_mod.Theme;
const Rect = draw.Rect;

const ms = std.time.ns_per_ms;

/// How many menus can be open at once, each opened from the one before.
pub const most_levels = 6;
/// The pointer rests this long on a row before the row's own menu opens.
pub const open_after_ns = 100 * ms;
/// On its way to that menu the pointer may stop this long on another row.
pub const cross_ns = 300 * ms;
/// Letters typed closer together than this are one word.
pub const letters_ns = 1000 * ms;

/// The colours a `Symbol` is drawn in.
pub const Inks = struct {
    /// Its lines.
    line: draw.Color,
    /// For the one part that may stand out.
    accent: draw.Color,
};

/// A small picture in front of a row, drawn by the app.
pub const Symbol = struct {
    /// Given to `paint`: which symbol. What it points to must stay while the menu is open.
    what: ?*const anyopaque = null,
    /// Draws it into `box`, which is as wide as it is high.
    paint: *const fn (what: ?*const anyopaque, list: *draw.List, box: Rect, inks: Inks) error{OutOfMemory}!void,
};

/// One row of a menu.
pub const Item = struct {
    /// What it says.
    words: []const u8 = "",
    /// What the app gets when it is picked.
    id: u32 = 0,
    /// Its shortcut, at the right end. Only shown: the app sees to the keys.
    hint: []const u8 = "",
    /// In front of the words. Rows without one keep the place free when another has one.
    symbol: ?Symbol = null,
    /// False: pale, and it can't be picked.
    enabled: bool = true,
    /// It is what is chosen now, or on: a line in the accent colour in front of it.
    chosen: bool = false,
    /// A menu of its own, which opens beside it.
    items: []const Item = &.{},
    /// A row to pick, or something between them.
    kind: enum { row, line, heading } = .row,

    /// A thin line between two groups of rows.
    pub const line: Item = .{ .kind = .line };

    /// Quiet words over a group of rows.
    pub fn heading(words: []const u8) Item {
        return .{ .words = words, .kind = .heading };
    }

    fn pickable(i: *const Item) bool {
        return i.kind == .row and i.enabled;
    }
    fn height(i: *const Item, m: *const theme_mod.Menu) f32 {
        return switch (i.kind) {
            .row, .heading => m.row,
            .line => line_row,
        };
    }
};

/// Where a menu opens.
pub const At = union(enum) {
    /// Below this, or above it: a button.
    below: Rect,
    /// The same for a button that shows one of several (a dropdown): the menu is at least as wide as this, and begins at the
    /// row that is chosen (`Item.chosen`).
    choice: Rect,
    /// At this point: a click.
    point: [2]f32,
};

/// One menu of those that are open.
pub const Level = struct {
    items: []const Item,
    /// How large it is where there is room.
    size: [2]f32,
    /// Where the platform put it, in the window's own logical pixels; null until it has. It may be lower than
    /// `size`: then its rows scroll.
    box: ?Rect = null,
    /// The row that stands out.
    lit: ?usize = null,
    /// The row whose menu is the next level.
    sub: ?usize = null,
    /// How far it is scrolled.
    scroll: scroll_mod.Scroll = .{},
    /// Tells one menu of this depth from the next.
    serial: u32 = 0,
    /// Something of it looks different from when `Open.paint` last drew it.
    changed: bool = true,
    /// How far down in the menu before the row is that it was opened from (`Open.rowOf`).
    from: f32 = 0,
    /// When it was drawn first, and how far it has grown, from 0 to 1.
    since: ?u64 = null,
    grown: f32 = 0,
    /// When it began to go back into its row, and how far it had grown then.
    going: ?struct { since: u64, from: f32 } = null,

    /// It has been growing since it was first drawn.
    fn grow(l: *Level, m: *const theme_mod.Menu, ui: *Ui) void {
        const now = ui.info.now;
        // Something of it is there in the first picture.
        if (l.since == null) l.since = now -| first_step;
        const gone = now -| l.since.?;
        if (!ui.motion or gone >= m.open_ns) {
            l.grown = 1;
            return;
        }
        const left = 1 - @as(f32, @floatFromInt(gone)) / @as(f32, @floatFromInt(m.open_ns));
        l.grown = 1 - left * left * left;
        ui.request(.frame);
    }

    fn shrink(l: *Level, m: *const theme_mod.Menu, ui: *Ui) void {
        const now = ui.info.now;
        if (l.going == null) l.going = .{ .since = now -| first_step, .from = l.grown };
        const gone = now -| l.going.?.since;
        if (!ui.motion or gone >= m.close_ns) {
            l.grown = 0;
            return;
        }
        l.grown = l.going.?.from * (1 - @as(f32, @floatFromInt(gone)) / @as(f32, @floatFromInt(m.close_ns)));
        ui.request(.frame);
    }

    fn light(l: *Level, row: ?usize) void {
        if (l.lit != row) l.changed = true;
        l.lit = row;
    }
};

/// How a menu ended.
pub const Result = union(enum) {
    /// Nothing was picked.
    closed,
    /// The `Item.id` of the row that was picked.
    picked: u32,
};

/// A menu that is open, and those opened from it. Points are in the window's logical pixels, times in monotonic ns.
pub const Open = struct {
    gpa: std.mem.Allocator,
    arena: std.heap.ArenaAllocator,
    /// The widget it was opened for (`Ui.openMenu`).
    of: Id,
    /// Where it was opened.
    at: At,
    fonts: *const text.Fonts,
    theme: *const Theme,
    /// The menus: the first, then each opened from the one before. The first `len` count.
    levels: [most_levels]Level = undefined,
    /// See `levels`.
    len: usize = 0,
    /// It is over, and how. Then destroy it.
    result: ?Result = null,
    serial: u32 = 0,
    /// A menu that goes back into its row: it can't be used any more. It was the level after the last one (`len`).
    leaving: ?Level = null,
    /// Where the pointer was first seen: until it moves it lights nothing.
    start: ?[2]f32 = null,
    /// Letting go of the button picks. Not when it is let go right where the menu was opened.
    ready: bool = false,
    /// The last place of the pointer on the row whose menu is open.
    apex: [2]f32 = .{ 0, 0 },
    last: [2]f32 = .{ 0, 0 },
    /// The row the pointer is waiting on, and until when.
    rest: ?struct { level: usize, row: ?usize, until: u64 } = null,
    letters: [32]u8 = undefined,
    letters_len: usize = 0,
    letters_at: u64 = 0,

    /// Opens a menu with a copy of `items`: they needn't stay. With `by_key` its first row is lit.
    pub fn create(gpa: std.mem.Allocator, of: Id, at: At, items: []const Item, by_key: bool, fonts: *const text.Fonts, theme: *const Theme) error{OutOfMemory}!*Open {
        const o = try gpa.create(Open);
        errdefer gpa.destroy(o);
        o.* = .{ .gpa = gpa, .arena = .init(gpa), .of = of, .at = at, .fonts = fonts, .theme = theme };
        errdefer o.arena.deinit();
        o.push(try copy(o.arena.allocator(), items, 0), by_key);
        if (at == .choice) {
            const l = &o.levels[0];
            l.size[0] = @max(l.size[0], @ceil(at.choice.w));
            for (l.items, 0..) |*i, row| if (i.chosen and i.pickable()) {
                l.lit = row;
                break;
            };
        }
        return o;
    }

    /// Frees it.
    pub fn destroy(o: *Open) void {
        o.arena.deinit();
        o.gpa.destroy(o);
    }

    fn copy(a: std.mem.Allocator, items: []const Item, depth: usize) error{OutOfMemory}![]const Item {
        const out = try a.dupe(Item, items);
        for (out) |*i| {
            i.words = try a.dupe(u8, i.words);
            i.hint = try a.dupe(u8, i.hint);
            // Deeper than they can be opened.
            i.items = if (depth + 1 < most_levels) try copy(a, i.items, depth + 1) else &.{};
        }
        return out;
    }

    fn push(o: *Open, items: []const Item, light: bool) void {
        o.serial += 1;
        o.levels[o.len] = .{ .items = items, .size = measure(o.fonts, o.theme, items), .serial = o.serial };
        o.len += 1;
        o.leaving = null;
        if (o.len > 1) o.levels[o.len - 1].from = o.rowOf(o.len - 1).y;
        if (light) o.go(.home, 0);
    }

    fn top(o: *Open) *Level {
        return &o.levels[o.len - 1];
    }

    /// Closes all that were opened from `level`.
    fn cut(o: *Open, level: usize) void {
        if (o.len > level + 1) {
            o.leaving = o.levels[level + 1];
            o.leaving.?.changed = true;
            if (o.leaving.?.box == null or o.leaving.?.grown == 0) o.leaving = null;
        }
        o.len = level + 1;
        o.levels[level].sub = null;
        o.rest = null;
    }

    fn openRow(o: *Open, level: usize, row: usize, light: bool) void {
        const l = &o.levels[level];
        o.rest = null;
        if (l.sub == row) {
            if (light and o.levels[level + 1].lit == null) o.go(.home, 0);
            return;
        }
        o.cut(level);
        if (o.len == most_levels) return;
        l.light(row);
        l.sub = row;
        o.apex = o.last;
        o.push(l.items[row].items, light);
    }

    /// Which level is at a point, and which of its rows.
    fn find(o: *const Open, p: [2]f32) ?struct { level: usize, row: ?usize } {
        var i = o.len;
        while (i > 0) {
            i -= 1;
            const l = &o.levels[i];
            const box = l.box orelse continue;
            if (!box.contains(p[0], p[1])) continue;
            const m = &o.theme.menu;
            const y = p[1] - box.y + l.scroll.offset;
            var at = m.pad;
            for (l.items, 0..) |*item, n| {
                const h = item.height(m);
                // The space between two rows is half the one's and half the other's.
                if (y >= at - m.gap / 2 and y < at + h + m.gap / 2) return .{ .level = i, .row = if (item.pickable()) n else null };
                at += h + m.gap;
            }
            return .{ .level = i, .row = null };
        }
        return null;
    }

    /// The pointer is here.
    pub fn pointer(o: *Open, x: f32, y: f32, at: u64) void {
        const p: [2]f32 = .{ x, y };
        const start = o.start orelse {
            // A menu that comes up under a still pointer isn't pointed at.
            o.start = p;
            o.last = p;
            return;
        };
        if (std.meta.eql(p, o.last)) return;
        const before = o.last;
        o.last = p;
        if (@abs(x - start[0]) + @abs(y - start[1]) > still_px) o.ready = true;
        const hit = o.find(p) orelse return o.leave();
        const l = &o.levels[hit.level];
        if (l.sub) |sub| {
            if (hit.row == sub) {
                o.apex = p;
                o.rest = null;
                l.light(sub);
                // Back on the row: nothing in its menu is pointed at any more.
                o.cutBelow(hit.level + 1);
                return;
            }
            const to = o.levels[hit.level + 1].box orelse return;
            if (crossing(o.apex, p, to)) {
                const nearer = @abs(p[0] - edge(p, to)) < @abs(before[0] - edge(p, to));
                if (nearer or o.rest == null) o.rest = .{ .level = hit.level, .row = hit.row, .until = at +| cross_ns } else o.rest.?.row = hit.row;
                return;
            }
        }
        o.settle(hit.level, hit.row, at);
    }

    fn cutBelow(o: *Open, level: usize) void {
        if (o.levels[level].sub != null) o.cut(level);
        o.levels[level].light(null);
    }

    fn settle(o: *Open, level: usize, row: ?usize, at: u64) void {
        const l = &o.levels[level];
        const same = l.lit == row and o.len == level + 1;
        if (same) if (o.rest) |r| if (r.level == level and r.row == row) return;
        o.cut(level);
        l.light(row);
        if (row) |r| if (l.items[r].items.len > 0) {
            o.rest = .{ .level = level, .row = row, .until = at +| open_after_ns };
        };
    }

    /// The side of `to` that faces `p`.
    fn edge(p: [2]f32, to: Rect) f32 {
        return if (to.x + to.w / 2 > p[0]) to.x else to.right();
    }

    /// Whether `p` is in the triangle from where the pointer left the row to the facing side of the row's menu.
    fn crossing(from: [2]f32, p: [2]f32, to: Rect) bool {
        const way = edge(p, to) - from[0];
        const gone = p[0] - from[0];
        if (way == 0 or gone / way < 0 or gone / way > 1) return false;
        const part = gone / way;
        const slack = 4;
        return p[1] >= from[1] + (to.y - from[1]) * part - slack and p[1] <= from[1] + (to.bottom() - from[1]) * part + slack;
    }

    /// The pointer is over none of them.
    pub fn leave(o: *Open) void {
        // The row whose menu is open stays lit: it is where that one belongs.
        o.top().light(null);
        if (o.rest) |r| if (r.level == o.len - 1) {
            o.rest = null;
        };
    }

    /// A button went down. False when it was outside: then the menu is closed.
    pub fn press(o: *Open, x: f32, y: f32) bool {
        const hit = o.find(.{ x, y }) orelse {
            o.result = .closed;
            return false;
        };
        o.start = .{ x, y };
        o.last = .{ x, y };
        o.ready = true;
        const row = hit.row orelse return true;
        const l = &o.levels[hit.level];
        if (l.items[row].items.len > 0) o.openRow(hit.level, row, false) else {
            o.cut(hit.level);
            l.light(row);
        }
        return true;
    }

    /// A button was let go.
    pub fn release(o: *Open, x: f32, y: f32) void {
        if (!o.ready) return;
        const hit = o.find(.{ x, y }) orelse return;
        const row = hit.row orelse return;
        const item = &o.levels[hit.level].items[row];
        if (item.items.len == 0) o.result = .{ .picked = item.id };
    }

    /// A key went down.
    pub fn key(o: *Open, k: event_mod.KeyEvent, at: u64) void {
        if (!k.down or k.mods.ctrl or k.mods.alt or k.mods.super) return;
        o.rest = null;
        const l = o.top();
        switch (k.key) {
            .up, .down, .home, .end => o.go(k.key, at),
            .enter, .space, .right => {
                const row = l.lit orelse return if (k.key == .right and !k.repeat) o.go(.home, at);
                const item = &l.items[row];
                if (!item.pickable()) return;
                if (item.items.len > 0) {
                    if (!k.repeat) o.openRow(o.len - 1, row, true);
                } else if (k.key != .right and !k.repeat) o.result = .{ .picked = item.id };
            },
            .left => if (o.len > 1) o.cut(o.len - 2),
            .escape => if (o.len > 1) o.cut(o.len - 2) else {
                o.result = .closed;
            },
            else => {},
        }
    }

    /// Lights the next row that can be picked, in the last level.
    fn go(o: *Open, k: event_mod.Key, at: u64) void {
        const l = o.top();
        const n = l.items.len;
        if (n == 0) return;
        const back = k == .up or k == .end;
        var i: usize = if (k == .up or k == .down) l.lit orelse (if (back) 0 else n - 1) else if (back) 0 else n - 1;
        for (0..n) |_| {
            i = if (back) (i + n - 1) % n else (i + 1) % n;
            if (l.items[i].pickable()) return o.show(i, at);
        }
    }

    fn show(o: *Open, row: usize, at: u64) void {
        const l = o.top();
        l.light(row);
        const m = &o.theme.menu;
        const y = topOf(m, l.items, row);
        const room = if (l.box) |b| b.h else l.size[1];
        // With its padding, so that the ends of the menu show too.
        l.scroll.limit(l.size[1] - room);
        l.scroll.show(y - m.pad, y + m.row + m.pad, room, at);
    }

    /// Letters were typed: to the next row that starts with them.
    pub fn typed(o: *Open, letters: []const u8, at: u64) void {
        if (at -| o.letters_at > letters_ns) o.letters_len = 0;
        // Space picks; it is a letter only inside a word.
        if (letters.len == 0 or o.letters_len == 0 and letters[0] == ' ') return;
        if (o.letters_len + letters.len > o.letters.len) return;
        @memcpy(o.letters[o.letters_len..][0..letters.len], letters);
        o.letters_len += letters.len;
        o.letters_at = at;
        o.rest = null;
        // The same letter again goes on to the next one.
        var word = o.letters[0..o.letters_len];
        const same = for (word) |c| {
            if (c != word[0]) break false;
        } else true;
        if (same) word = word[0..1];
        const l = o.top();
        const n = l.items.len;
        const from = if (l.lit) |i| (if (same) i + 1 else i) else 0;
        for (0..n) |k| {
            const i = (from + k) % n;
            if (l.items[i].pickable() and std.ascii.startsWithIgnoreCase(l.items[i].words, word)) return o.show(i, at);
        }
    }

    /// What was waited for, if its time has come.
    pub fn update(o: *Open, now: u64) void {
        const r = o.rest orelse return;
        if (now < r.until) return;
        o.rest = null;
        o.settle(r.level, r.row, now);
        o.rest = null;
        if (r.row) |row| if (o.levels[r.level].items[row].items.len > 0) o.openRow(r.level, row, false);
    }

    /// When to call `update`, or null.
    pub fn deadline(o: *const Open) ?u64 {
        return if (o.rest) |r| r.until else null;
    }

    /// The row that `level` was opened from, in the box of the one before: `level` opens beside it, over that one's edge,
    /// so that the row and its menu touch. It is moved up so far that both first rows are level. `level` isn't the first.
    pub fn rowOf(o: *const Open, level: usize) Rect {
        const l = &o.levels[level - 1];
        const m = &o.theme.menu;
        return .{ .x = m.pad, .y = topOf(m, l.items, l.sub.?) - m.pad - l.scroll.offset, .w = (l.box orelse Rect{ .w = l.size[0] }).w - 2 * m.pad, .h = m.row };
    }

    /// The platform says where it put `level`, in the window's own logical pixels.
    pub fn placed(o: *Open, level: usize, box: Rect) void {
        const l = &o.levels[level];
        if (l.box) |old| {
            if (std.meta.eql(old, box)) return;
        } else if (l.lit) |row| {
            // It opens with that row in sight.
            l.scroll.limit(l.size[1] - box.h);
            l.scroll.jump(topOf(&o.theme.menu, l.items, row) + o.theme.menu.row / 2 - box.h / 2);
        }
        l.box = box;
        // The row it belongs to reaches over to it.
        if (level > 0) o.levels[level - 1].changed = true;
    }

    /// The lit row `r` of `level`, on to its own menu where that is open beside it: as if one came out of the other.
    fn joined(o: *const Open, level: usize, r: Rect) Rect {
        if (level + 1 >= o.len) return r;
        const from = o.levels[level].box orelse return r;
        const to = o.levels[level + 1].box orelse return r;
        // One shape has no edge to run into.
        if (o.joins(level + 1, from, to)) return r;
        // Past the edge, where its round corners are cut off.
        const more = o.theme.menu.pad + o.theme.menu.radius;
        return switch (sideOf(from, to, o.theme.menu.pad) orelse return r) {
            .right => .{ .x = r.x, .y = r.y, .w = r.w + more, .h = r.h },
            .left => .{ .x = r.x - more, .y = r.y, .w = r.w + more, .h = r.h },
        };
    }

    /// Draws `level` in its own window: `box` is where the menu is in it. Between `Ui.beginFrame` and `endFrame`. While it
    /// grows it asks for the next frame.
    pub fn paint(o: *Open, ui: *Ui, level: usize, box: Rect) void {
        const l = &o.levels[level];
        l.changed = false;
        l.grow(&o.theme.menu, ui);
        o.put(ui, l, level, box) catch ui.fail(error.OutOfMemory);
    }

    /// Draws the menu that is `leaving`, as `paint` does. Once it is gone, `leaving` is null.
    pub fn paintLeaving(o: *Open, ui: *Ui, box: Rect) void {
        const l = if (o.leaving) |*l| l else return;
        l.changed = false;
        l.shrink(&o.theme.menu, ui);
        o.put(ui, l, o.len, box) catch ui.fail(error.OutOfMemory);
        if (l.grown == 0) o.leaving = null;
    }

    /// The menu before `l`, in the pixels of `l`'s window, where `l` is at `box` when it is open. `depth` is `l`'s.
    fn upOf(o: *const Open, l: *const Level, depth: usize, box: Rect) ?Rect {
        if (depth == 0) return null;
        const up = o.levels[depth - 1].box orelse return null;
        const mine = l.box orelse return null;
        return .{ .x = box.x + up.x - mine.x, .y = box.y + up.y - mine.y, .w = up.w, .h = up.h };
    }

    /// Where it starts to grow from.
    fn bud(o: *const Open, l: *const Level, up: ?Rect, box: Rect) Rect {
        const m = &o.theme.menu;
        if (up) |u| {
            // The end of its row.
            const h = @min(m.row, box.h);
            return .{ .x = if (box.x < u.x) u.x else u.right() - m.pad, .y = std.math.clamp(u.y + l.from + m.pad, box.y, box.bottom() - h), .w = @min(m.pad, box.w), .h = h };
        }
        const mine = l.box orelse box;
        const h = @min(m.row + 2 * m.pad, box.h);
        return switch (o.at) {
            .below, .choice => |r| .{ .x = box.x, .y = if (mine.y < r.y) box.bottom() - h else box.y, .w = std.math.clamp(r.w, box.w / 2, box.w), .h = h },
            // The corner at the click.
            .point => |p| .{ .x = if (mine.x + mine.w / 2 < p[0]) box.x + box.w / 2 else box.x, .y = if (mine.y + mine.h / 2 < p[1]) box.bottom() - h else box.y, .w = box.w / 2, .h = h },
        };
    }

    /// The edges of `l` that `up` shares with it, if they can be one shape.
    fn joins(o: *const Open, depth: usize, up: ?Rect, box: Rect) bool {
        const m = &o.theme.menu;
        const u = up orelse return false;
        if (m.join != .joined or m.colors.fill.a < 1) return false;
        const side = sideOf(u, box, m.pad) orelse return false;
        // Turned back over the one before that, whose curves would be in the way.
        if (depth > 1) if (o.levels[depth - 2].box) |b| if (o.levels[depth - 1].box) |mid| if (sideOf(b, mid, m.pad) != side) return false;
        return true;
    }

    fn put(o: *Open, ui: *Ui, l: *Level, level: usize, full: Rect) error{OutOfMemory}!void {
        const t = o.theme;
        const m = &t.menu;
        const list = &ui.list;
        const up = o.upOf(l, level, full);
        const box = if (l.grown >= 1) full else mix(o.bud(l, up, full), full, l.grown);
        if (o.joins(level, up, full)) {
            const size = ui.info.size;
            const all: Rect = .{ .w = @floatFromInt(size[0]), .h = @floatFromInt(size[1]) };
            try list.element(rows_domain +% 2);
            try joined_mod.paint(list, ui.info.scale, all, up.?, box, .{
                .fill = m.colors.fill,
                .edge = m.colors.border,
                .edge_width = t.border_width,
                .radius = m.radius,
                .exponent = t.exponent,
                .shadow = shadowOf(m),
                .pad = m.pad,
            });
        } else try panel(ui, box, m.radius);
        if (l.grown >= 1) return o.rows(ui, l, level, full);
        // What is in it is where it stays, and comes in as it grows, inside the edge.
        const over = box.inset(2 * t.border_width);
        if (over.isEmpty()) return;
        try list.pushClip(over);
        try o.rows(ui, l, level, full);
        const veil = 1 - std.math.clamp((l.grown - shows_from) / (1 - shows_from), 0, 1);
        try list.element(rows_domain +% 3);
        try list.box(over, .{ .radius = draw.corner.inside(m.radius, 2 * t.border_width, t.exponent), .exponent = t.exponent, .fill = m.colors.fill.withAlpha(m.colors.fill.a * veil) }, null);
        try list.popClip();
    }

    fn rows(o: *Open, ui: *Ui, l: *Level, level: usize, box: Rect) error{OutOfMemory}!void {
        const t = o.theme;
        const m = &t.menu;
        const list = &ui.list;
        l.scroll.limit(l.size[1] - box.h);
        if (l.scroll.most > 0) ui.scrollArea("rows", box, .{ .down = &l.scroll, .hands_on = false }) else l.scroll.offset = 0;
        const symbols = for (l.items) |*i| {
            if (i.symbol != null) break true;
        } else false;
        const accent = accentOf(t);
        const words = wordStyle(o.fonts, m.words);
        const small = wordStyle(o.fonts, m.hint);
        const inner = box.inset(t.border_width);
        try list.element(rows_domain);
        try list.pushClip(inner);
        var y = box.y + m.pad - l.scroll.offset;
        for (l.items, 0..) |*item, n| {
            const h = item.height(m);
            const r: Rect = .{ .x = box.x + m.pad, .y = y, .w = box.w - 2 * m.pad, .h = h };
            y += h + m.gap;
            if (r.bottom() < inner.y or r.y > inner.bottom()) continue;
            const row_id = id_mod.of(id_mod.root ^ level, "row") +% n *% 0x9e37_79b9;
            if (item.kind == .row) if (ui.claim(row_id, .item, item.words)) |st| {
                st.rect = r;
                st.enabled = item.enabled;
                st.checked = item.chosen;
                ui.drawn(st);
            };
            try list.element(row_id ^ rows_domain);
            if (item.kind == .line) {
                // On whole pixels, so that all of them are as thick as the edge.
                const s = ui.info.scale;
                const thin = s.line(t.border_width) / s.factor();
                const in = m.side - line_past;
                try list.box(.{ .x = r.x + in, .y = s.onPixel(r.y + (r.h - t.border_width) / 2), .w = r.w - 2 * in, .h = thin }, .{ .fill = m.colors.border }, null);
                continue;
            }
            if (l.lit == n) try list.box(if (l.sub == n) o.joined(level, r) else r, .{ .radius = draw.corner.inside(m.radius, m.pad, t.exponent), .exponent = t.exponent, .fill = m.colors.hover }, null);
            const middle = r.y + r.h / 2;
            if (item.chosen) try list.box(.{ .x = r.x + mark, .y = middle - r.h / 4, .w = mark, .h = r.h / 2 }, .{ .radius = mark / 2, .exponent = draw.circle_exponent, .fill = accent }, null);
            const quiet = if (item.enabled) t.dim else t.disabled_text;
            var x = r.x + m.side;
            if (symbols) {
                if (item.symbol) |s| try s.paint(s.what, list, .{ .x = x, .y = middle - m.symbol / 2, .w = m.symbol, .h = m.symbol }, .{ .line = quiet, .accent = if (item.enabled) accent else quiet });
                if (item.kind == .row) x += m.symbol + m.side;
            }
            var end = r.right() - m.side;
            if (item.items.len > 0) {
                const size = arrowOf(m);
                try list.svg(.{ .x = end - size + size * arrow_air, .y = middle - size / 2, .w = size, .h = size }, .{ 24, 24 }, "M9 5l7 7-7 7", .{ .stroke = quiet, .stroke_width = t.symbol_line });
                end -= arrowRoom(m);
            }
            if (item.hint.len > 0) {
                const w = text.measure(o.fonts, small, item.hint);
                end -= w;
                _ = try line(ui, small, end, middle, quiet, item.hint, w, null);
                end -= 2 * m.side;
            }
            const color = if (item.kind == .heading) t.dim else if (item.enabled) m.colors.text else t.disabled_text;
            const style = if (item.kind == .heading) small else words;
            _ = try line(ui, style, x, middle, color, item.words, text.measure(o.fonts, style, item.words), end - x + text_slack);
        }
        try list.element(rows_domain +% 1);
        try list.popClip();
        if (l.scroll.most > 0) ui.scrollBar("bar", box, &l.scroll, l.size[1], .{});
    }
};

/// Keys of what a menu draws.
const rows_domain: u64 = 0x6d65_6e75_0000_0001;

/// How high a row with a line is, and how far the line goes past where the words begin.
const line_row: f32 = 5;
const line_past = 2;
/// The mark of a chosen row: how thick it is, and how far from the row's edge.
const mark = 2;
/// How much of an arrow's box is air at its tip, which may reach past where the words end.
const arrow_air = 1.0 / 6.0;
/// What a menu opens with in its first picture: a step of it, as nothing isn't worth a picture.
const first_step = 8 * ms;
/// What is in a menu that opens shows once so much of it is there.
const shows_from = 0.3;
/// A press that opened a menu may move so far and still be a click, in logical pixels.
const still_px = 4;
/// Two widths that were added up in another order may differ by less: no reason to cut the words.
const text_slack = 0.5;
/// How much of `shadow_blur` a shadow is seen for. That is 2.5 sigma: less than one step of 255 is left of it there.
const shadow_seen = 1.25;

/// How large the arrow of a row with a menu of its own is, and the room it takes with the air before it.
fn arrowOf(m: *const theme_mod.Menu) f32 {
    return 0.75 * m.symbol;
}
fn arrowRoom(m: *const theme_mod.Menu) f32 {
    return arrowOf(m) * (1 - arrow_air) + m.side;
}

fn accentOf(t: *const Theme) draw.Color {
    return if (t.chosen_edge.isClear()) t.primary.fill else t.chosen_edge;
}

fn wordStyle(fonts: *const text.Fonts, s: theme_mod.TextStyle) text.Style {
    return .{ .face = fonts.byWeight(s.weight), .size = s.size };
}

fn line(ui: *Ui, style: text.Style, x: f32, middle: f32, color: draw.Color, words: []const u8, w: f32, most: ?f32) error{OutOfMemory}!f32 {
    return text.render.addMeasured(&ui.list, ui.fonts, style, x, middle - ui.fonts.get(style.face).lineHeight(style.size) / 2, color, words, w, most);
}

/// The side of `a` that `b` opened at, over the space at its edge. Null where it isn't at one.
fn sideOf(a: Rect, b: Rect, pad: f32) ?enum { left, right } {
    if (@abs(b.x - (a.right() - pad)) <= 1) return .right;
    if (@abs(b.right() - (a.x + pad)) <= 1) return .left;
    return null;
}

fn mix(a: Rect, b: Rect, t: f32) Rect {
    const x = a.x + (b.x - a.x) * t;
    const y = a.y + (b.y - a.y) * t;
    return .{ .x = x, .y = y, .w = a.right() + (b.right() - a.right()) * t - x, .h = a.bottom() + (b.bottom() - a.bottom()) * t - y };
}

fn shadowOf(m: *const theme_mod.Menu) ?draw.Shadow {
    return if (m.colors.shadow.isClear()) null else .{ .dy = m.shadow_dy, .blur = m.shadow_blur, .color = m.colors.shadow };
}

/// What menus and tips are drawn on.
fn panel(ui: *Ui, box: Rect, radius: f32) error{OutOfMemory}!void {
    const m = &ui.theme.menu;
    try ui.list.element(rows_domain +% 2);
    try ui.list.box(box, .{
        .radius = radius,
        .exponent = ui.theme.exponent,
        .fill = m.colors.fill,
        .border = .{ .width = if (m.colors.border.isClear()) 0 else ui.theme.border_width, .color = m.colors.border },
    }, shadowOf(m));
}

/// How much room a menu beside another needs around it: for its shadow, and for the curves where they meet.
pub fn roomBeside(t: *const Theme) [4]f32 {
    var out = shadowRoom(t);
    if (t.menu.join == .joined) for (&out) |*side| {
        side.* = @max(side.*, @ceil(t.menu.radius) + 2 * t.border_width);
    };
    return out;
}

/// How far the shadow goes past a menu or tip: left, top, right, bottom.
pub fn shadowRoom(t: *const Theme) [4]f32 {
    const m = &t.menu;
    if (m.colors.shadow.isClear()) return @splat(0);
    const r = @ceil(m.shadow_blur * shadow_seen);
    return .{ r, @max(r - m.shadow_dy, 0), r, r + m.shadow_dy };
}

fn topOf(m: *const theme_mod.Menu, items: []const Item, row: usize) f32 {
    var y = m.pad;
    for (items[0..row]) |*i| y += i.height(m) + m.gap;
    return y;
}

/// How large a menu with these rows is, in whole logical pixels.
pub fn measure(fonts: *const text.Fonts, t: *const Theme, items: []const Item) [2]f32 {
    const m = &t.menu;
    var widest: f32 = 0;
    var symbols = false;
    for (items) |*i| {
        if (i.symbol != null) symbols = true;
        const heading = i.kind == .heading;
        var w = text.measure(fonts, wordStyle(fonts, if (heading) m.hint else m.words), i.words);
        if (i.hint.len > 0) w += 2 * m.side + text.measure(fonts, wordStyle(fonts, m.hint), i.hint);
        if (i.items.len > 0) w += arrowRoom(m);
        widest = @max(widest, w);
    }
    if (symbols) widest += m.symbol + m.side;
    const h = topOf(m, items, items.len) - (if (items.len > 0) m.gap else 0) + m.pad;
    return .{ std.math.clamp(@ceil(widest + 2 * (m.side + m.pad)), m.narrowest, @max(m.narrowest, m.widest)), @ceil(h) };
}

/// The words that show beside something the pointer rests on.
pub const Tip = struct {
    words: []const u8,
    /// What it is about, in the window's logical pixels: the tip goes below it.
    by: Rect,

    /// How large it is, in whole logical pixels.
    pub fn size(it: Tip, fonts: *const text.Fonts, t: *const Theme) [2]f32 {
        const style = wordStyle(fonts, t.menu.hint);
        const most = t.menu.widest;
        return .{ @min(@ceil(text.measure(fonts, style, it.words) + 2 * t.tip.pad_x), most), @ceil(fonts.get(style.face).lineHeight(style.size) + 2 * t.tip.pad_y) };
    }

    /// Draws it in its own window, in `box`. Between `Ui.beginFrame` and `endFrame`.
    pub fn paint(it: Tip, ui: *Ui, box: Rect) void {
        it.put(ui, box) catch ui.fail(error.OutOfMemory);
    }

    fn put(it: Tip, ui: *Ui, box: Rect) error{OutOfMemory}!void {
        try panel(ui, box, @min(ui.theme.tip.radius, box.h / 2));
        const style = wordStyle(ui.fonts, ui.theme.menu.hint);
        _ = try line(ui, style, box.x + ui.theme.tip.pad_x, box.y + box.h / 2, ui.theme.menu.colors.text, it.words, text.measure(ui.fonts, style, it.words), box.w - 2 * ui.theme.tip.pad_x + text_slack);
    }
};

/// What a `Ui` keeps of its menus and tips. All of it is empty while none is open.
pub const Desk = struct {
    /// A menu to open, until the platform takes it.
    wish: ?*Open = null,
    /// Whose menu is open.
    open: ?Id = null,
    /// What was picked, for the widget that opened it.
    picked: ?struct { of: Id, id: u32, at: ?u64 } = null,
    /// The right button went down over an area that has a menu.
    second: ?struct { of: Id, x: f32, y: f32, at: ?u64 } = null,
    /// The widget made last, for `Ui.tip`.
    last: ?Id = null,
    tip: TipState = .{},
};

/// When a tip comes and goes.
pub const TipState = struct {
    /// What the pointer rests on, if that has a tip.
    of: ?Id = null,
    /// When it comes, or came.
    due: u64 = 0,
    out: bool = false,
    /// The frame it was last asked for in.
    seen: u64 = 0,
    /// When the last one went.
    left: ?u64 = null,
    /// A press or a key sent it away; it doesn't come again until the pointer has been elsewhere.
    away: ?Id = null,
    by: Rect = .{},
    words: std.ArrayList(u8) = .empty,

    /// The pointer rests this long.
    pub const rest_ns = 500 * ms;
    /// When another one was out only just now, it comes at once.
    pub const again_ns = 300 * ms;

    fn hide(s: *TipState, at: u64) void {
        if (s.out) s.left = at;
        s.of = null;
        s.out = false;
    }
};

/// What `Ui.tip` does.
pub fn tip(ui: *Ui, words: []const u8) void {
    const s = &ui.menus.tip;
    const id = ui.menus.last orelse return;
    const over = ui.hot == id or groupOf(ui, ui.hot) == id;
    if (!over or words.len == 0) return;
    if (ui.active != null or ui.menus.open != null or s.away == id) return;
    const now = ui.info.now;
    if (s.of != id) {
        // One is out already, or was just now: the person is reading them.
        const reading = s.out or (if (s.left) |l| now -| l < TipState.again_ns else false);
        s.of = id;
        s.out = false;
        s.due = if (reading) now else now +| TipState.rest_ns;
    }
    s.seen = ui.frame_no;
    if (now < s.due) return ui.request(.{ .at = s.due });
    if (!s.out or !std.mem.eql(u8, s.words.items, words)) {
        s.words.clearRetainingCapacity();
        s.words.appendSlice(ui.gpa, words) catch return ui.fail(error.OutOfMemory);
    }
    s.out = true;
    for (ui.states.items) |*st| if (st.id == id) if (st.hit) |h| {
        s.by = h.rect;
    };
}

fn groupOf(ui: *const Ui, id: ?Id) ?Id {
    const i = id orelse return null;
    for (ui.states.items) |*st| if (st.id == i) return if (st.hit) |h| h.group else null;
    return null;
}

/// The end of a frame: a tip nobody asked for any more goes.
pub fn endTip(ui: *Ui) void {
    const s = &ui.menus.tip;
    if (s.of != null and s.seen != ui.frame_no) s.hide(ui.info.now);
}

/// The pointer moved, or something was pressed or typed.
pub fn stirTip(ui: *Ui, what: enum { moved, acted }, at: ?u64) void {
    const s = &ui.menus.tip;
    switch (what) {
        .moved => {
            if (s.away != null and ui.hot != s.away) s.away = null;
            // It waits until the pointer rests.
            if (s.of != null and !s.out) if (at) |t| {
                s.due = t +| TipState.rest_ns;
            };
        },
        .acted => {
            s.away = s.of orelse ui.hot;
            if (s.out) ui.needs = true;
            s.of = null;
            s.out = false;
            s.left = null;
        },
    }
}

/// What `Ui.openMenu` does.
pub fn open(ui: *Ui, of: Id, at: At, items: []const Item, by_key: bool) ?*Open {
    if (items.len == 0) return null;
    const o = Open.create(ui.gpa, of, at, items, by_key, ui.fonts, ui.theme) catch {
        ui.fail(error.OutOfMemory);
        return null;
    };
    if (ui.menus.wish) |old| old.destroy();
    ui.menus.wish = o;
    ui.menus.open = of;
    return o;
}

/// See `Ui.menuButton`.
pub fn menuButton(ui: *Ui, words: []const u8, items: []const Item, options: button_mod.Options) ?u32 {
    const id = id_mod.of(ui.scopeId(), options.key orelse words);
    var o = options;
    o.at_press = true;
    o.held = options.held or ui.menus.open == id;
    if (button_mod.button(ui, words, o)) if (state_mod.shown(ui, id)) |h| {
        _ = open(ui, id, .{ .below = h.rect }, items, ui.focus_visible);
    };
    return ui.takePicked(id);
}

/// See `Ui.menuArea`.
pub fn menuArea(ui: *Ui, key: []const u8, rect: draw.Rect) ?[2]f32 {
    const last = ui.menus.last;
    defer ui.menus.last = last;
    const id = menuId(ui, key);
    const st = ui.claim(id, .menu_area, key) orelse return null;
    if (st.shared) return null;
    st.rect = rect;
    ui.drawn(st);
    const s = ui.menus.second orelse return null;
    if (s.of != id or ui.took != .none or ui.click_len > 0) return null;
    ui.menus.second = null;
    hands_mod.caused(ui, .click, s.at);
    return .{ s.x, s.y };
}

/// The id of the menu called `key` in the current scope: another one than a widget's of that name.
pub fn menuId(ui: *const Ui, key: []const u8) Id {
    return id_mod.of(ui.scopeId(), key) ^ 0x6d65_6e75_0000_0002;
}

/// See `Ui.takePicked`.
pub fn takePicked(ui: *Ui, id: Id) ?u32 {
    const p = ui.menus.picked orelse return null;
    if (p.of != id or ui.took != .none or ui.click_len > 0) return null;
    // Two menus have this name now: `endFrame` throws it away.
    if (state_mod.isShared(ui, id)) return null;
    ui.menus.picked = null;
    hands_mod.caused(ui, .click, p.at);
    return p.id;
}
