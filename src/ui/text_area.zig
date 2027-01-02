//! The text field with several lines: a note, a message, a comment.
//!
//! ```zig
//! const State = struct { words: zui.ui.TextArea = .{}, ... };
//!
//! if (ui.textArea("Message", &s.words, .{ .hint = "Write a message", .rows = 3, .most_rows = 8 }).changed) s.saveLater();
//! ```
//!
//! **The words are the app's**, in a `TextArea` it keeps, as with a text field: `text`, `set` and `deinit`. A line ends with "\n".
//!
//! **Long lines** go on below, broken between words. Nothing is added to the words for that.
//!
//! **How high it is:** `Options.rows`, and with `most_rows` it grows as more is written. Beyond that it scrolls, with the wheel,
//! the touchpad or its bar, and the caret stays in sight as one writes.
//!
//! **The pointer and the keyboard** do what they do in a text field, and: Up and Down go by lines as they are seen, and keep to
//! their place across; Page Up and Page Down go by what is in sight; Home and End go to the ends of the line, with Ctrl to those of
//! everything. A third click picks the line up to its break. Held above or below, the pointer pulls the text along.
//!
//! **Enter** begins a new line, and with Ctrl it is the app's (`Said.entered`). Where Enter sends, as in a chat, say `.enter = .app`:
//! then Shift and Enter begin a new line. Tab goes on to the next control, as everywhere.
//!
//! It isn't an editor for code or for books: all is in one style, and 64 KB is the most that can be written (`text.Field.most_lines`).
//!
//! **How it stays quick.** Where the lines break is kept, and worked out again only for the line that was written in, or for
//! all of them when the width changes. Only what is in sight is drawn.
//!
//! Its id is its name in the current scope, or `Options.key`. Queries: `Ui.find(.text, name)`.

const std = @import("std");
const draw = @import("draw");
const text = @import("text");
const Ui = @import("ui.zig").Ui;
const types = @import("types.zig");
const id_mod = @import("id.zig");
const event = @import("event.zig");
const flex_mod = @import("flex.zig");
const rich_mod = @import("rich.zig");
const layout = @import("layout.zig");
const scroll = @import("scroll.zig");
const drag_mod = @import("drag.zig");
const writing = @import("writing.zig");

const Words = text.Field;
const Id = id_mod.Id;
const Said = writing.Said;
const Look = writing.Look;
const Press = writing.Press;

/// The lines people type in, as the app keeps them. `.{}` is an empty one.
pub const TextArea = struct {
    /// The words, the caret, what is picked, and undo.
    field: Words = .{ .lines = true },
    /// How far it is scrolled.
    scroll: scroll.Scroll = .{},
    /// Typing went here in the last build. The widget's own, like all below.
    on: bool = false,
    press: Press = .{},
    /// The person picked words that the middle button doesn't know of yet.
    fresh: bool = false,
    /// The caret is where a line was broken: at the end of the upper one, and not at the start of the lower.
    upper: bool = false,
    /// Where across the field Up and Down keep to.
    goal: ?f32 = null,
    /// The caret went somewhere, and is to be in sight.
    follow: bool = false,
    flow: Flow = .{},
    plan: Plan = .{},

    /// Gives its memory back: `gpa` is the `Ui`'s.
    pub fn deinit(f: *TextArea, gpa: std.mem.Allocator) void {
        f.field.deinit(gpa);
        f.flow.rows.deinit(gpa);
        f.* = undefined;
    }

    /// What is typed. Good until it changes.
    pub fn text(f: *const TextArea) []const u8 {
        return f.field.text();
    }

    /// How many rows it should have room for.
    fn wanted(f: *const TextArea) u32 {
        return std.math.clamp(@as(u32, @intCast(f.flow.rows.items.len)), f.plan.rows[0], f.plan.rows[1]);
    }

    /// Puts other words there, seen from their start, with the caret before them. There is nothing to undo then.
    pub fn set(f: *TextArea, gpa: std.mem.Allocator, words: []const u8) void {
        f.field.set(gpa, words, 0);
        f.scroll.jump(0);
        f.upper = false;
        f.goal = null;
    }
};

/// What it is painted from, once it has its place.
const Plan = struct {
    id: Id = 0,
    state: ?u32 = null,
    enabled: bool = true,
    style: text.Style = .{},
    pad: f32 = 0,
    look: Look = .{},
    /// How high a row is, on whole device pixels, and the space above the first and below the last.
    row: f32 = 1,
    over: f32 = 0,
    rows: [2]u16 = .{ 1, 1 },
    enter: Enter = .line,
    /// So many rows it was given room for.
    given: u32 = 0,
    hint: union(enum) { now: []const u8, later: flex_mod.Span } = .{ .now = "" },
};

/// What Enter does.
pub const Enter = enum {
    /// It begins a new line. With Ctrl it is the app's.
    line,
    /// It is the app's (`Said.entered`): it sends. With Shift it begins a new line.
    app,
};

/// How a text field with several lines is made.
pub const Options = struct {
    /// Its id instead of its name, in the current scope.
    key: ?[]const u8 = null,
    /// False: drawn faded; it takes no focus and nothing changes the words.
    enabled: bool = true,
    /// Typing goes there as soon as it appears.
    autofocus: bool = false,
    /// Words shown while it is empty.
    hint: []const u8 = "",
    /// How many lines it has room for.
    rows: u16 = 4,
    /// It grows up to so many as more is written. Less than `rows`: it doesn't.
    most_rows: u16 = 0,
    /// What Enter does.
    enter: Enter = .line,
    /// How wide it is. `.fit`: as the theme has it, less where there is no room.
    width: types.Size = .fit,
    /// How high it is, in a `flex`. `.fit`: its rows. `.grow` fills what is left of a page.
    height: types.Size = .fit,
    /// The font and size of the words; null for the theme's.
    style: ?text.Style = null,
    /// Space between its sides and the words; null for the theme's.
    pad: ?f32 = null,
    /// Its colours and corners; null for the theme's. Start from `ui.text_field.Look.of(ui.theme)`, which is the same.
    look: ?Look = null,
};

/// Where each row starts, as the words are broken at a width.
const Flow = struct {
    /// In bytes. Never empty once it was worked out: no words are one row.
    rows: std.ArrayList(u32) = .empty,
    wide: f32 = -1,
    style: text.Style = .{},
    face: u32 = 0,
    /// Where letters come from that the face lacks (`text.Others.number`).
    others: u32 = 0,
    changes: u32 = 0,
    len: usize = 0,

    /// Works out what changed since the last time.
    fn update(w: *Flow, ui: *Ui, f: *Words, style: text.Style, wide: f32) error{OutOfMemory}!void {
        const face = ui.fonts.get(style.face).variationKey();
        const others = ui.fonts.othersNumber();
        const words = f.text();
        const same = w.rows.items.len > 0 and w.wide == wide and w.face == face and w.others == others and std.meta.eql(w.style, style);
        if (same and w.changes == f.changes) return;
        // From the start of the first line that changed to that of the first one after which nothing did. `null`: to the end.
        var from: usize = 0;
        var to: ?usize = null;
        if (same) {
            const least = @min(w.len, words.len);
            const head = @min(f.kept[0], least);
            const tail = @min(f.kept[1], least - head);
            from = text.field.lineStart(words, head);
            if (std.mem.findScalarPos(u8, words, words.len - tail, '\n')) |n| to = n + 1;
        }
        var more: std.ArrayList(u32) = .empty;
        defer more.deinit(ui.gpa);
        var at = from;
        while (true) {
            const n = std.mem.findScalarPos(u8, words, at, '\n');
            const all = words[at .. n orelse words.len];
            var it: text.Breaks = .{ .fonts = ui.fonts, .style = style, .words = std.mem.trimEnd(u8, all, "\r"), .most = wide };
            while (it.next()) |piece| try more.append(ui.gpa, @intCast(at + piece[0]));
            at = (n orelse break) + 1;
            if (to) |t| if (at >= t) break;
        }
        if (same) {
            const rows = w.rows.items;
            const a = firstFrom(rows, from);
            const b = if (to) |t| firstFrom(rows, t + w.len - words.len) else rows.len;
            try w.rows.replaceRange(ui.gpa, a, b - a, more.items);
            for (w.rows.items[a + more.items.len ..]) |*r| r.* = @intCast(r.* + words.len - w.len);
        } else {
            w.rows.clearRetainingCapacity();
            try w.rows.appendSlice(ui.gpa, more.items);
        }
        w.wide = wide;
        w.style = style;
        w.face = face;
        w.others = others;
        w.changes = f.changes;
        w.len = words.len;
        f.kept = @splat(words.len);
    }

    /// The first row that starts at `at` or after it.
    fn firstFrom(rows: []const u32, at: usize) usize {
        var low: usize = 0;
        var high = rows.len;
        while (low < high) {
            const mid = (low + high) / 2;
            if (rows[mid] < at) low = mid + 1 else high = mid;
        }
        return low;
    }
};

/// One row as it is drawn.
const Row = struct {
    /// Where it starts, and its words with the blanks it was broken at, but not the "\n".
    start: usize,
    words: []const u8,
    /// A "\n" ends it, or nothing comes after it. Otherwise it was broken.
    hard: bool,
    style: text.Style,
    rtl: bool,

    fn end(r: *const Row) usize {
        return r.start + r.words.len;
    }
};

/// The field as the frame on screen shows it.
const Area = struct {
    ui: *Ui,
    f: *TextArea,
    rect: draw.Rect,

    fn row(a: Area, i: usize) Row {
        const words = a.f.text();
        const rows = a.f.flow.rows.items;
        const start = rows[i];
        const last = i + 1 == rows.len;
        const all = words[start..if (last) words.len else rows[i + 1]];
        const hard = last or (all.len > 0 and all[all.len - 1] == '\n');
        const shown = if (!last and hard) std.mem.trimEnd(u8, all[0 .. all.len - 1], "\r") else all;
        const line_end = if (std.mem.findScalarPos(u8, words, start, '\n')) |n| n else words.len;
        const rtl = rich_mod.runsLeft(words[text.field.lineStart(words, start)..line_end], words[start..][0..shown.len]);
        var style = a.f.plan.style;
        style.direction = if (rtl) .rtl else .ltr;
        return .{ .start = start, .words = shown, .hard = hard, .style = style, .rtl = rtl };
    }

    /// Which row the caret is in.
    fn caretRow(a: Area) usize {
        const rows = a.f.flow.rows.items;
        const at = a.f.field.caret;
        const i = Flow.firstFrom(rows, at + 1) - 1;
        return if (a.f.upper and i > 0 and rows[i] == at and a.f.text()[at - 1] != '\n') i - 1 else i;
    }

    fn left(a: Area) f32 {
        return a.rect.x + a.f.plan.pad;
    }

    /// Where a row's letters begin: at the left, or so that they end at the right.
    fn startOf(a: Area, r: *const Row, width: f32) f32 {
        return if (r.rtl) a.rect.right() - a.f.plan.pad - width else a.left();
    }

    /// Where the caret is in its row, across the window.
    fn caretX(a: Area, r: *const Row) f32 {
        var stops: text.caret.Stops = .init(a.ui.fonts, r.style, r.words);
        var x: f32 = 0;
        while (stops.next()) |s| if (r.start + s.at <= a.f.field.caret) {
            x = s.x;
        };
        return a.startOf(r, stops.width()) + x;
    }

    /// Puts the caret into row `i`, at `x` across the window.
    fn place(a: Area, i: usize, x: f32, select: bool) void {
        const r = a.row(i);
        const from = a.startOf(&r, if (r.rtl) text.measure(a.ui.fonts, r.style, r.words) else 0);
        a.to(&r, r.start + text.caret.near(a.ui.fonts, r.style, r.words, x - from), select);
    }

    /// Puts it at a place of a row. The end of one that was broken is before the blank there, or beside the last letter.
    fn to(a: Area, r: *const Row, at: usize, select: bool) void {
        const f = a.f;
        const broken = !r.hard and at == r.end();
        const blank = broken and std.mem.endsWith(u8, r.words, " ") and r.words.len > 1;
        f.field.place(if (blank) at - 1 else at, select);
        f.upper = broken and !blank;
    }

    /// The row at `y` in the window, or the nearest one.
    fn rowAt(a: Area, y: f32) usize {
        const p = &a.f.plan;
        const n = (y - a.rect.y - p.over + a.f.scroll.offset) / p.row;
        return @min(std.math.lossyCast(usize, @max(n, 0)), a.f.flow.rows.items.len - 1);
    }

    /// The letter under the pointer.
    fn under(a: Area) usize {
        const r = a.row(a.rowAt(a.f.press.now[1]));
        const from = a.startOf(&r, if (r.rtl) text.measure(a.ui.fonts, r.style, r.words) else 0);
        return r.start + text.caret.under(a.ui.fonts, r.style, r.words, a.f.press.now[0] - from);
    }

    /// See `writing.Turn.serve`, like those below.
    pub fn drag(a: Area, d: drag_mod.Drag) void {
        const f = a.f;
        const p = &f.press;
        p.now = .{ d.x, d.y };
        f.goal = null;
        switch (d.phase) {
            .grab => if (p.grab(&d) == 1) {
                a.place(a.rowAt(d.y), d.x, d.mods.shift);
            } else {
                f.upper = false;
                p.take(&f.field, a.piece());
            },
            .move => if (p.held) a.reach(),
            .release, .cancel => p.held = false,
        }
    }
    pub fn key(a: Area, k: event.KeyEvent) bool {
        if (!a.edit(k)) return false;
        a.f.follow = true;
        return true;
    }
    pub fn aim(a: Area, at: [2]f32) void {
        a.place(a.rowAt(at[1]), at[0], false);
    }
    pub fn wrote(a: Area) void {
        a.f.follow = true;
        a.f.upper = false;
        a.f.goal = null;
    }
    pub fn settle(a: Area) error{OutOfMemory}!void {
        try a.f.flow.update(a.ui, &a.f.field, a.f.plan.style, a.f.flow.wide);
    }

    /// The word under the pointer, or after three clicks its whole line with the break.
    fn piece(a: Area) [2]usize {
        const words = a.f.text();
        if (a.f.press.clicks.count == 2) return a.f.field.wordAt(a.under());
        const at = a.row(a.rowAt(a.f.press.now[1])).start;
        return .{ text.field.lineStart(words, at), if (std.mem.findScalarPos(u8, words, at, '\n')) |n| n + 1 else words.len };
    }

    /// Picks up to the pointer.
    fn reach(a: Area) void {
        const p = &a.f.press;
        if (p.clicks.count == 1) return a.place(a.rowAt(p.now[1]), p.now[0], true);
        a.f.upper = false;
        p.stretch(&a.f.field, a.piece());
    }

    /// Moves the text along while the pointer is held above or below it with more to see there.
    pub fn pullAlong(a: Area) void {
        const p = &a.f.press;
        const over = if (p.now[1] < a.rect.y) p.now[1] - a.rect.y else @max(p.now[1] - a.rect.bottom(), 0);
        const s = &a.f.scroll;
        if (!p.held or over == 0 or (if (over < 0) s.offset <= 0 else s.offset >= s.most)) {
            p.pulled = 0;
            return;
        }
        const by = p.pullBy(a.ui, over);
        if (by == 0) return;
        s.jump(s.track.state(a.ui.info.now).value + by);
        _ = s.frame(a.ui.info.now, a.ui.info.scale);
        a.reach();
    }

    /// Up, Down and the keys for a page.
    fn rowsOn(a: Area, by: isize, select: bool) void {
        const f = a.f;
        const at = a.caretRow();
        const r = a.row(at);
        const goal = f.goal orelse a.caretX(&r);
        const last = f.flow.rows.items.len - 1;
        f.upper = false;
        // Beyond the first and the last there is only the end of all.
        if (by < 0 and at == 0) return f.field.place(0, select);
        if (by > 0 and at == last) return f.field.place(f.text().len, select);
        a.place(@intCast(std.math.clamp(@as(isize, @intCast(at)) + by, 0, @as(isize, @intCast(last)))), goal, select);
        f.goal = goal;
    }

    /// Whether the key was for the words.
    fn edit(a: Area, k: event.KeyEvent) bool {
        const f = a.f;
        if (!k.down or k.mods.alt or k.mods.super) return false;
        const page: isize = @trunc(@max(@floor((a.rect.h - a.f.plan.over) / a.f.plan.row) - 1, 1));
        switch (k.key) {
            .up, .down, .page_up, .page_down => a.rowsOn(switch (k.key) {
                .up => -1,
                .down => 1,
                .page_up => -page,
                else => page,
            }, k.mods.shift),
            .home, .end => {
                f.goal = null;
                if (k.mods.ctrl) {
                    f.upper = false;
                    return writing.editLine(&f.field, a.ui.gpa, k, false);
                }
                const r = a.row(a.caretRow());
                a.to(&r, if (k.key == .home) r.start else r.end(), k.mods.shift);
            },
            .enter => {
                if (k.mods.ctrl or (f.plan.enter == .app and !k.mods.shift)) return false;
                f.goal = null;
                f.upper = false;
                f.field.put(a.ui.gpa, "\n");
            },
            else => {
                const r = a.row(a.caretRow());
                if (!writing.editLine(&f.field, a.ui.gpa, k, r.rtl)) return false;
                f.goal = null;
                f.upper = false;
            },
        }
        return true;
    }
};

/// What `Ui.textArea` does.
pub fn textArea(ui: *Ui, name: []const u8, f: *TextArea, options: Options) Said {
    const said = act(ui, name, f, &options) catch blk: {
        ui.fail(error.OutOfMemory);
        break :blk Said{};
    };
    const p = &f.plan;
    const h = @as(f32, @floatFromInt(p.given)) * p.row + 2 * p.over;
    const t = ui.theme;
    if (!ui.flexible()) {
        const wide = writing.widthIn(ui, options.width);
        const place_key = ui.placeKey();
        paint(f, ui, .{ .rect = ui.place(wide, h), .key = place_key });
        return said;
    }
    // Read before it is written over.
    const hint = p.hint.now;
    p.hint = .{ .later = ui.region.copy(ui.gpa, hint) orelse {
        ui.fail(error.OutOfMemory);
        return said;
    } };
    const node: layout.Node = .{ .w = options.width, .h = options.height, .content = .{
        .w = t.field_width,
        .min_w = @min(t.field_width, 2 * (p.pad + t.control_height)),
        .h = h,
        .baseline = p.over + ui.fonts.get(p.style.face).ascent(p.style.size),
    } };
    const Later = struct {
        fn paintLater(ctx: *anyopaque, u: *Ui, area: types.Area) void {
            paint(@ptrCast(@alignCast(ctx)), u, area);
        }
    };
    flex_mod.record(ui, node, .{ .custom = .{ .ctx = f, .paint = &Later.paintLater, .scope = ui.scopeId() } });
    return said;
}

/// What `Ui.textAreaAt` does.
pub fn textAreaAt(ui: *Ui, name: []const u8, rect: draw.Rect, f: *TextArea, options: Options) Said {
    const said = act(ui, name, f, &options) catch blk: {
        ui.fail(error.OutOfMemory);
        break :blk Said{};
    };
    paint(f, ui, .{ .rect = rect, .key = id_mod.of(ui.scopeId(), options.key orelse name) ^ rows_domain << 1 });
    return said;
}

/// Takes what the person did since the last build, and notes what to paint. Places are as the frame on screen shows them.
fn act(ui: *Ui, name: []const u8, f: *TextArea, options: *const Options) error{OutOfMemory}!Said {
    const id = id_mod.of(ui.scopeId(), options.key orelse name);
    const style: text.Style = options.style orelse .{ .face = ui.faces.body, .size = ui.theme.body.size };
    const high = ui.fonts.get(style.face).lineHeight(style.size);
    f.field.lines = true;
    f.plan = .{
        .id = id,
        .enabled = options.enabled,
        .style = style,
        .pad = options.pad orelse ui.theme.field_pad,
        .look = options.look orelse .of(ui.theme),
        .row = @max(ui.info.scale.onPixel(high), ui.info.scale.fromDevice(1)),
        .over = @max((ui.theme.control_height - high) / 2, 0),
        .rows = .{ @max(options.rows, 1), @max(options.most_rows, options.rows, 1) },
        .enter = options.enter,
        .hint = .{ .now = options.hint },
    };
    f.plan.given = f.plan.rows[0];
    const st = ui.claim(id, .text, name) orelse return .{};
    f.plan.state = ui.indexOf(st);
    st.enabled = options.enabled;
    st.focusable = options.enabled;
    st.drags = options.enabled;
    if (st.fresh or !options.enabled) {
        f.on = false;
        f.press = .{};
    }
    var said: Said = .{};
    const before = f.field.changes;
    if (options.enabled) {
        if (st.fresh and options.autofocus and ui.focus != id) {
            ui.focus = id;
            ui.refresh();
        }
        if (ui.focus == id and !f.on) f.follow = true;
        f.on = ui.focus == id;
        said.focused = f.on;
        // Before it was ever painted there is nothing to aim at.
        if (f.flow.rows.items.len > 0) {
            const turn: writing.Turn = .{ .ui = ui, .id = id, .field = &f.field, .press = &f.press, .fresh = &f.fresh };
            said.key = try turn.serve(Area{ .ui = ui, .f = f, .rect = if (st.hit) |h| h.rect else .{} });
        }
    } else ui.letGo(id);
    said.changed = f.field.changes != before;
    if (f.flow.rows.items.len > 0) {
        try f.flow.update(ui, &f.field, style, f.flow.wide);
        f.plan.given = f.wanted();
    }
    return said;
}

/// Rows are painted under the widget's paint key mixed with this and their number.
const rows_domain: u64 = 0x7465_7874_0000_0003;

/// The scroll bar is nearer to a field's edge than to a page's, and as far from both of its round corners.
const bar_gap = 3;
const bar_end = 5;
/// How wide a picked line break is shown, in ems.
const break_wide = 0.4;

/// Draws it in its place: from here on input finds it there.
fn paint(f: *TextArea, ui: *Ui, area: types.Area) void {
    ui.placeState(f.plan.state, area.rect);
    paintAll(f, ui, area) catch ui.fail(error.OutOfMemory);
}

fn paintAll(f: *TextArea, ui: *Ui, area: types.Area) error{OutOfMemory}!void {
    const p = &f.plan;
    const l = &p.look;
    const list = &ui.list;
    const rect = area.rect;
    const scale = ui.info.scale;
    const shows: f32 = if (p.enabled) 1 else ui.theme.disabled_fill;
    const typing = f.on and ui.window_focused;
    const ink = if (p.enabled) l.text else ui.theme.disabled_text;

    try f.flow.update(ui, &f.field, p.style, @max(rect.w - 2 * p.pad - writing.caret_width, 1));
    // The next build gives it the room it needs at this width.
    if (f.wanted() != p.given) {
        p.given = f.wanted();
        ui.refresh();
    }
    const a: Area = .{ .ui = ui, .f = f, .rect = rect };
    const count = f.flow.rows.items.len;
    const all = @as(f32, @floatFromInt(count)) * p.row + 2 * p.over;
    const caret_row = a.caretRow();

    f.scroll.limit(all - rect.h);
    if (f.follow) {
        f.follow = false;
        const top = @as(f32, @floatFromInt(caret_row)) * p.row;
        const now = f.scroll.heading();
        if (top < now) f.scroll.jump(top) else if (top + p.row + 2 * p.over > now + rect.h) f.scroll.jump(top + p.row + 2 * p.over - rect.h);
    }
    // In a scope of its own: the field has the name already.
    ui.scope(p.id);
    defer ui.end();
    ui.scrollArea("rows", rect, .{ .down = &f.scroll });

    try list.element(area.key);
    try writing.box(list, rect, l, typing, shows);

    const inside = rect.inset(l.edge.width);
    const picked = f.field.range();
    const face = ui.fonts.get(p.style.face);
    const high = face.lineHeight(p.style.size);
    const above = scale.onPixel(rect.y + p.over) - f.scroll.offset;
    {
        try list.pushClip(.{ .x = a.left() - 1, .y = inside.y, .w = @max(rect.w - 2 * p.pad + 2, 0), .h = inside.h });
        defer list.popClip() catch ui.fail(error.OutOfMemory);
        if (f.text().len == 0) {
            const hint = switch (p.hint) {
                .now => |s| s,
                .later => |s| ui.region.bytesOf(s),
            };
            try list.element(area.key ^ rows_domain);
            if (hint.len > 0) _ = try text.addText(list, ui.fonts, p.style, a.left(), above, if (p.enabled) l.hint else ui.theme.disabled_text, hint, @max(rect.w - 2 * p.pad, 0));
        }
        const first: usize = @trunc(@max((inside.y - above) / p.row, 0));
        for (first..count) |i| {
            const top = above + @as(f32, @floatFromInt(i)) * p.row;
            if (top >= inside.bottom()) break;
            const r = a.row(i);
            try list.element(std.hash.Wyhash.hash(area.key ^ rows_domain, std.mem.asBytes(&i)));
            const width = text.measure(ui.fonts, r.style, r.words);
            const start = a.startOf(&r, width);
            if (f.on and picked[0] < picked[1] and picked[0] <= r.end() and picked[1] > r.start)
                try mark(a, &r, start, width, top, picked);
            if (r.words.len > 0) _ = try text.render.addMeasured(list, ui.fonts, r.style, start, top + (p.row - high) / 2, ink, r.words, width, null);
            if (i == caret_row and typing and picked[0] == picked[1]) {
                // A blank that sticks out takes the caret along to the edge, and no further.
                const x = std.math.clamp(a.caretX(&r), a.left(), @max(rect.right() - p.pad - writing.caret_width, a.left()));
                try list.element(area.key ^ rows_domain << 2);
                try writing.caret(list, scale, x, top, top + p.row, l.text);
            }
        }
    }
    ui.scrollBar("bar", inside, &f.scroll, all - (rect.h - inside.h), .{ .gap = bar_gap, .ends = .{ bar_end, bar_end } });
}

/// Behind what is picked of a row. Where its break is picked too, a little more.
fn mark(a: Area, r: *const Row, start: f32, width: f32, top: f32, picked: [2]usize) error{OutOfMemory}!void {
    const ui = a.ui;
    const p = &a.f.plan;
    const scale = ui.info.scale;
    const back = if (ui.window_focused) p.look.picked else p.look.picked.fade(writing.picked_away);
    const style: draw.BoxStyle = .{ .fill = back };
    var marks: text.caret.Marks = .init(ui.fonts, r.style, r.words, .{ picked[0] -| r.start, @min(picked[1] - r.start, r.words.len) });
    while (marks.next()) |m|
        try ui.list.box(.fromCorners(scale.onPixel(start + m[0]), top, scale.onPixel(start + m[1]), top + p.row), style, null);
    if (!r.hard or picked[1] <= r.end()) return;
    const stub = p.style.size * break_wide;
    const from = if (r.rtl) start - stub else start + width;
    try ui.list.box(.fromCorners(scale.onPixel(from), top, scale.onPixel(from + stub), top + p.row), style, null);
}
