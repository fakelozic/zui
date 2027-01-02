//! Cards side by side, as many in a row as the window has room for: the apps of a store, pictures, albums.
//!
//! ```zig
//! const State = struct { shelf: zui.parts.Grid = .{}, ... };
//!
//! zui.parts.grid(ui, "apps", rect, &s.shelf, .{ .count = apps.len, .least = 180, .high = 84 });
//! defer ui.end();
//! for (s.shelf.first..s.shelf.end) |i| { // only those in sight
//!     const card = zui.parts.card(ui, &s.shelf, i, apps[i].id, .{});
//!     defer ui.end();
//!     if (card.clicked) s.open(i);
//!     ui.label("{s}", .{apps[i].name});
//! }
//! ```
//!
//! **Columns.** All cards are equally wide, `Options.least` or more, and fill the width. When the window changes and another number
//! of them fits in a row, the card at the top stays there.
//!
//! **Thousands of them** cost what the window shows: build those from `Grid.first` to `Grid.end`.
//!
//! **The keyboard.** The grid is one stop for Tab. The arrows, Home, End, Page Up and Page Down go from card to card and bring it
//! into sight; Enter and Space click it. A click with the pointer brings the keyboard there too.
//!
//! **A card is known by its key**, such as the id of what it shows, and never by its place: when another one comes in before it,
//! a click and the keyboard stay with it.
//!
//! What is in a card is the app's: it is a column, and a `flex` in it can fill it. What sticks out is cut away. Something
//! that is pressed for itself, such as a button, can lie in it.
//!
//! It isn't for a `flex`, as every scroll area: give it a place of its own, or the `paint` of a `custom`.
//!
//! Made from `Ui.scrollArea`, `Ui.scrollBar`, `Ui.keyArea`, `Ui.pressArea` and `Ui.columnAt`.
//! Queries: `Ui.find(.keys, name)`, and for a card `Ui.find(.button, CardOptions.name)`.

const std = @import("std");
const draw = @import("draw");
const ui_layer = @import("ui");

const Ui = ui_layer.Ui;

/// A grid as the app keeps it. `.{}` is one at its start.
pub const Grid = struct {
    /// The cards in sight in this frame: from `first`, and up to `end` without it.
    first: usize = 0,
    /// See `first`.
    end: usize = 0,
    /// The card the keyboard is on, or was on last.
    at: usize = 0,
    /// How far it is scrolled.
    scroll: ui_layer.scroll.Scroll = .{},
    /// Where the cards are. The part's own, like all below.
    plan: Plan = .{},
    /// The key of the card the keyboard is on, once that was seen.
    id: ?ui_layer.Id = null,
    /// Enter came, and the card hasn't been built yet.
    enter: bool = false,
    focused: bool = false,
    ring: bool = false,
    /// The card with that key was built since the last frame began.
    seen: bool = false,
    /// What it is called, for the keyboard.
    name: []const u8 = "",
    /// The card at the top, how much of its row is above, and where the grid was scrolled to then: for another number of columns.
    top: usize = 0,
    part: f64 = 0,
    top_at: f64 = -1,

    /// How many cards are in a row.
    pub fn columns(g: *const Grid) usize {
        return g.plan.columns;
    }

    /// Where card `i` is in the window. Good between `grid` and its `end`.
    pub fn place(g: *const Grid, i: usize) draw.Rect {
        const p = &g.plan;
        const col: f32 = @floatFromInt(i % p.columns);
        const row: f64 = @floatFromInt(i / p.columns);
        return .{ .x = p.x + col * p.step[0], .y = @floatCast(p.y + row * p.step[1] - g.scroll.exact), .w = p.card[0], .h = p.card[1] };
    }

    /// Brings card `i` into sight, and the keyboard to it once it is in the grid.
    pub fn show(g: *Grid, ui: *const Ui, i: usize) void {
        g.at = i;
        g.id = null;
        const p = &g.plan;
        if (p.room <= 0) return;
        const top = @as(f64, @floatFromInt(i / p.columns)) * p.step[1];
        g.scroll.show(top, top + p.card[1] + 2 * p.pad, p.room, ui.eventTime());
    }
};

/// Where the cards are, logical pixels on whole device pixels.
const Plan = struct {
    columns: usize = 1,
    /// The corner of the first card, were nothing scrolled.
    x: f32 = 0,
    y: f64 = 0,
    card: [2]f32 = .{ 0, 0 },
    /// From one to the next.
    step: [2]f32 = .{ 1, 1 },
    pad: f32 = 0,
    room: f32 = 0,
};

/// How much of the accent a chosen card has behind it and in its edge, and how much more behind it under the pointer: what is in it is
/// read on top of that.
const chosen_fill = 0.28;
const chosen_hover = 0.08;
const chosen_edge = 0.7;

/// How a grid is made.
pub const Options = struct {
    /// How many cards there are in all.
    count: usize,
    /// As wide as a card is at least, logical pixels. Where not even one fits, it is as wide as there is room.
    least: f32 = 160,
    /// How high a card is, besides what `shape` gives it.
    high: f32 = 0,
    /// How high a card is for its width: 0.75 for pictures of 4 to 3, with `high` for the words under them.
    shape: f32 = 0,
    /// Between two cards, both ways.
    gap: f32 = 12,
    /// Around them all, within the grid. The scroll bar lies in it.
    pad: f32 = 16,
};

/// Opens a grid of cards in `rect`; close it with `Ui.end`. Between the two, build the cards `Grid.first` to `Grid.end`.
pub fn grid(ui: *Ui, name: []const u8, rect: draw.Rect, g: *Grid, options: Options) void {
    const old = g.plan;
    g.plan = planFor(ui.info.scale, rect, options);
    const p = &g.plan;
    const rows = @divCeil(options.count, p.columns);
    const all = @as(f64, @floatFromInt(rows)) * p.step[1] - (p.step[1] - p.card[1]) + 2 * p.pad;
    const long: f32 = if (rows == 0) 0 else @floatCast(all);

    g.scroll.limit(long - rect.h);
    if (old.room > 0 and (old.columns != p.columns or old.step[1] != p.step[1])) {
        // The same card at the top, and as much of it. Changed again before anyone scrolled, it is still that one.
        if (g.top_at != g.scroll.exact) {
            const row = @floor(g.scroll.exact / old.step[1]);
            g.top = std.math.lossyCast(usize, row) *| old.columns;
            g.part = g.scroll.exact / old.step[1] - row;
        }
        g.scroll.jump((@as(f64, @floatFromInt(g.top / p.columns)) + g.part) * p.step[1]);
        _ = g.scroll.frame(ui.info.now, ui.info.scale);
        g.top_at = g.scroll.exact;
    }

    ui.columnAt(name, rect, .{ .clip = true });
    const keys = ui.keyArea(name, rect);
    g.name = name;
    // It is gone, or somewhere else: the keyboard stays at the place.
    if (!g.seen and g.at >= g.first and g.at < g.end) g.id = null;
    g.seen = false;
    if (options.count == 0) g.enter = false;
    g.focused = keys.focused;
    g.ring = keys.ring;
    g.at = @min(g.at, options.count -| 1);
    while (ui.typed(keys)) |typed| switch (typed) {
        .text => {},
        .key => |k| go(ui, g, k, options.count),
    };

    ui.scrollArea("cards", rect, .{ .down = &g.scroll });
    ui.scrollBar("bar", rect, &g.scroll, long, .{});
    // From the top of the first card to the top of the window.
    const above = g.scroll.exact + rect.y - p.y;
    const first = (above + (p.step[1] - p.card[1])) / p.step[1];
    const end = (above + rect.h) / p.step[1];
    g.first = @min(std.math.lossyCast(usize, @floor(@max(first, 0))) * p.columns, options.count);
    g.end = @max(g.first, @min(std.math.lossyCast(usize, @ceil(@max(end, 0))) *| p.columns, options.count));
}

fn planFor(scale: draw.Scale, rect: draw.Rect, o: Options) Plan {
    const f = scale.factor();
    const pad = scale.onPixel(@max(o.pad, 0));
    const gap = scale.onPixel(@max(o.gap, 0));
    const inner = @max(rect.w - 2 * pad, 1 / f);
    const columns: usize = @max(std.math.lossyCast(usize, @floor((inner + gap) / (@max(o.least, 1) + gap) + 1e-3)), 1);
    const n: f32 = @floatFromInt(columns);
    // All are equally wide, in whole pixels; what is left over lies half on each side.
    const w = @max(@floor((inner - gap * (n - 1)) / n * f + 1e-3), 1) / f;
    const h = @max(@round((w * @max(o.shape, 0) + @max(o.high, 0)) * f), 1) / f;
    const over = inner - n * w - (n - 1) * gap;
    return .{
        .columns = columns,
        .x = scale.onPixel(rect.x + pad + over / 2),
        .y = scale.onPixel(rect.y) + pad,
        .card = .{ w, h },
        .step = .{ w + gap, h + gap },
        .pad = pad,
        .room = rect.h,
    };
}

/// What a key does.
fn go(ui: *Ui, g: *Grid, k: ui_layer.event.KeyEvent, count: usize) void {
    if (count == 0 or k.mods.ctrl) return;
    const p = &g.plan;
    const n = p.columns;
    const last = count - 1;
    const page = n * @max(std.math.lossyCast(usize, @floor((p.room - 2 * p.pad) / p.step[1])), 1);
    const col = g.at % n;
    const to = switch (k.key) {
        .left => g.at -| 1,
        .right => @min(g.at + 1, last),
        .up => if (g.at >= n) g.at - n else g.at,
        // From the row before the last there may be nothing right below: then it is the last one.
        .down => if (g.at / n < last / n) @min(g.at + n, last) else g.at,
        .page_up => if (g.at >= page) g.at - page else col,
        .page_down => if (g.at + page <= last) g.at + page else if (last / n * n + col <= last) last / n * n + col else last,
        .home => 0,
        .end => last,
        .enter, .space => {
            if (!k.repeat) g.enter = true;
            return look(ui, g, g.at);
        },
        else => return,
    };
    if (to != g.at) g.id = null;
    g.at = to;
    look(ui, g, to);
}

/// Brings it into sight. What Enter is for is there at once, so that it can be built and clicked.
fn look(ui: *Ui, g: *Grid, i: usize) void {
    const id = g.id;
    g.show(ui, i);
    g.id = id;
    if (g.enter) g.scroll.jump(g.scroll.heading());
}

/// How a card is made.
pub const CardOptions = struct {
    /// What tests find it by.
    name: []const u8 = "Card",
    /// False: it can't be clicked.
    enabled: bool = true,
    /// It is the one chosen, or one of them: it is tinted in the theme's colour.
    chosen: bool = false,
    /// `.plain` is only the pointer's tint, for pictures; the others are those of a button.
    kind: ui_layer.ButtonKind = .normal,
    /// Its corners; null for the theme's.
    radius: ?f32 = null,
    /// Between its edge and what is in it.
    pad: f32 = 12,
    /// Between the things in it.
    gap: f32 = 4,
};

/// A card in this frame.
pub const Card = struct {
    /// It was pressed and let go, or Enter or Space was. True once for each.
    clicked: bool = false,
    /// The pointer is over it.
    hovered: bool = false,
    /// The keyboard is on it.
    on: bool = false,
    /// Where it is in the window.
    rect: draw.Rect = .{},
};

/// Opens card `i` of a grid, known by `key`: a string, or a plain value such as the id of what it shows. It is a column; close it with
/// `Ui.end`.
pub fn card(ui: *Ui, g: *Grid, i: usize, key: anytype, options: CardOptions) Card {
    const t = ui.theme;
    const rect = g.place(i);
    const radius = options.radius orelse t.radius;
    ui.columnAt(key, rect, .{});
    const id = ui.scopeId();
    const p = ui.pressArea(options.name, rect, .{ .enabled = options.enabled, .focusable = false });
    ui.end();

    if (p.clicked) {
        g.at = i;
        g.id = id;
        // The keyboard comes along.
        ui.focusOn(g.name);
    }
    // What is at its place changed, or it is seen for the first time.
    if (g.id == null and g.at == i) g.id = id;
    if (g.id == id) {
        g.seen = true;
        // Something came in before it. What was built already may look as if the keyboard were there.
        if (g.at != i) ui.refresh();
        g.at = i;
    }
    const on = g.focused and g.at == i;
    const clicked = p.clicked or (g.enter and g.at == i and options.enabled);
    if (g.at == i) g.enter = false;

    draw: {
        const l = switch (options.kind) {
            .plain => ui_layer.button.shade(t.plain, p.shown),
            .primary => ui_layer.button.shade(t.primary, p.shown),
            .normal => ui_layer.button.shade(t.normal, p.shown),
        };
        // Told from the keyboard's ring, which is a thick line outside it.
        const fill = if (options.chosen) t.primary.fill.withAlpha(chosen_fill + chosen_hover * p.shown.hover) else l.fill;
        ui.list.element(id) catch |e| break :draw ui.fail(e);
        ui.list.box(rect, .{
            .radius = radius,
            .exponent = t.exponent,
            .fill = if (options.enabled) fill else fill.fade(t.disabled_fill),
            .border = .{ .width = t.border_width, .color = if (options.chosen) t.focus.fade(chosen_edge) else l.border },
        }, null) catch |e| break :draw ui.fail(e);
        if (on and g.ring) ui.focusRing(rect, radius);
    }
    ui.columnAt(key, rect, .{ .pad = options.pad, .gap = options.gap, .clip = true });
    return .{ .clicked = clicked, .hovered = p.hovered, .on = on, .rect = rect };
}
