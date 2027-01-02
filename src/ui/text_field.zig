//! The text field: one line people type in, with what they expect of it anywhere on their desktop.
//!
//! ```zig
//! const City = struct { name: zui.ui.TextField = .{}, ... };
//!
//! const said = ui.textField("City", &s.name, .{ .hint = "Search a city" });
//! if (said.changed) s.search(s.name.text());
//! if (said.entered()) s.open();
//! ```
//!
//! **The words are the app's**, in a `TextField` it keeps: read them with `text`, change them with `set`, and
//! give them back with `deinit` and the allocator the `Ui` has (`zui.run`: `init.gpa`).
//!
//! **The pointer.** A press puts the caret between the two nearest letters, a drag picks from there, and
//! a press with Shift picks up to it. A double click picks a word and a drag from it goes on by whole
//! words; a third click picks everything. Held beyond an end, the pointer pulls the text along, faster the further
//! away it is, and at the same speed on every screen.
//!
//! **The keyboard.** Tab comes to it with everything picked. The arrows, Home and End move, with Ctrl by
//! words, with Shift they pick; Backspace and Delete take away; Ctrl+A, C, X, V, Z, Shift+Z and Y do what they
//! do everywhere, and so do Ctrl+Insert, Shift+Insert and Shift+Delete. Keys it has no use for (Enter, Escape, Up and
//! Down) are the app's: `Said.key`.
//!
//! **Long text** moves along so that the caret is always in sight. A field nobody types in shows its start.
//!
//! **Looks.** `Look.of` has the theme's: a quiet edge, which takes the focus colour while typing goes there. An
//! app changes any of it with `Options.look`. The caret doesn't blink: an app nobody uses sleeps.
//!
//! **Clipboard.** The field says what it wants (`Ui.takeClip`) and the platform brings it (`Ui.paste`): `zui.run`
//! does, as long as it is asked for typing (`.text = true`).
//!
//! **Passwords.** With `Options.secret` it shows dots, and an eye at its end shows the letters. They are dots again after
//! Enter, and when typing goes elsewhere. Nothing is copied or cut out of it, and nothing is kept to undo. It says when Caps
//! Lock is on. The words stay in memory that never reaches the disk (`text.Field.hide`), but for letters that are shown: those are
//! in the picture, and in what it is drawn from.
//!
//! ```zig
//! if (ui.textField("Password", &s.password, .{ .secret = .{}, .hint = "Password" }).entered()) s.login();
//! ```
//!
//! Its id is its name in the current scope, or `Options.key`. Queries: `Ui.find(.text, name)`.
//! `text.Field` is the line without looks and pointer, for an app that draws its own.

const std = @import("std");
const draw = @import("draw");
const text = @import("text");
const Ui = @import("ui.zig").Ui;
const types = @import("types.zig");
const id_mod = @import("id.zig");
const event = @import("event.zig");
const writing = @import("writing.zig");
const flex_mod = @import("flex.zig");
const layout = @import("layout.zig");
const drag_mod = @import("drag.zig");

const Press = writing.Press;
const caret_width = writing.caret_width;
const Words = text.Field;
const Id = id_mod.Id;

/// The colours and corners of a text field.
pub const Look = writing.Look;
/// What the person did with it since the last build.
pub const Said = writing.Said;
/// What a key does to a line of text. True: it was for the line.
pub const edit = writing.edit;

/// A line people type in, as the app keeps it. `.{}` is an empty one.
pub const TextField = struct {
    /// The words, the caret, what is picked, and undo.
    field: Words = .{},
    /// How far the words are moved to the left, logical pixels. The widget's own, like all below.
    shift: f32 = 0,
    /// The same as it was painted last, on a whole device pixel.
    painted: f32 = 0,
    /// Typing went here in the last build.
    on: bool = false,
    press: Press = .{},
    /// A password's letters are to be seen.
    shown: bool = false,
    /// The person picked words that the middle button doesn't know of yet.
    fresh: bool = false,
    plan: Plan = .{},

    /// Gives its memory back: `gpa` is the `Ui`'s.
    pub fn deinit(f: *TextField, gpa: std.mem.Allocator) void {
        f.field.deinit(gpa);
        f.* = undefined;
    }

    /// What is typed. Good until it changes.
    pub fn text(f: *const TextField) []const u8 {
        return f.field.text();
    }

    /// Puts other words there, the caret after them. There is nothing to undo then.
    pub fn set(f: *TextField, gpa: std.mem.Allocator, words: []const u8) void {
        f.field.set(gpa, words, 0);
        f.field.move(.on, .all, false);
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
    /// A password's, if it is one: its words are dots.
    dots: bool = false,
    eye: ?struct { id: Id, state: ?u32 = null, lit: bool = false, ring: bool = false } = null,
    /// Caps Lock is on.
    caps: bool = false,
    /// Kept in the region's bytes, or the app's own when it is painted at once.
    hint: union(enum) { now: []const u8, later: flex_mod.Span } = .{ .now = "" },
};

/// How a text field is made.
pub const Options = struct {
    /// Its id instead of its name, in the current scope.
    key: ?[]const u8 = null,
    /// False: drawn faded; it takes no focus and nothing changes the words.
    enabled: bool = true,
    /// Typing goes there as soon as it appears: the one field of a page or a menu that just opened.
    autofocus: bool = false,
    /// Words shown while it is empty.
    hint: []const u8 = "",
    /// How wide it is. `.fit`: as the theme has it, less where there is no room.
    width: types.Size = .fit,
    /// The font and size of the words; null for the theme's.
    style: ?text.Style = null,
    /// Space between its edge and the words; null for the theme's.
    pad: ?f32 = null,
    /// Its colours and corners; null for the theme's. Start from `Look.of(ui.theme)`.
    look: ?Look = null,
    /// It is for a password. Once it was, its `TextField` stays one.
    secret: ?Secret = null,
};

/// The words of a password field, for an app in another language.
pub const Secret = struct {
    /// For the eye, while the letters are dots.
    show: []const u8 = "Show password",
    /// For the eye, while they can be read.
    hide: []const u8 = "Hide password",
    /// Where the hint is, while it is empty and Caps Lock is on.
    caps: []const u8 = "Caps Lock is on",
};

/// The words are painted under the widget's paint key mixed with this.
const words_domain: u64 = 0x7465_7874_0000_0001;
/// And the eye under it mixed with this; its id is the field's with the same.
const eye_domain: u64 = 0x7465_7874_0000_0002;

/// How wide the eye's plate is, and what else is at the end of a password field. Logical pixels.
const eye_wide: f32 = 28;
const eye_side: f32 = 4;
const sign: f32 = 16;
/// How much lower than wide it is, so that it stays clear of the field's edge.
const eye_low = 2;
/// How much of the words' colour lies behind it under the pointer.
const eye_lit = 0.1;
/// From one dot of a hidden password to the next, and how large a dot is, in ems: about as wide as letters are.
const dot_step = 0.6;
const dot_size = 0.38;

/// What `Ui.textField` does.
pub fn textField(ui: *Ui, name: []const u8, f: *TextField, options: Options) Said {
    const t = ui.theme;
    const said = act(ui, name, f, &options);
    const p = &f.plan;
    const h = t.control_height;
    if (!ui.flexible()) {
        const wide = writing.widthIn(ui, options.width);
        const key = ui.placeKey();
        paint(f, ui, .{ .rect = ui.place(wide, h), .key = key });
        return said;
    }
    const hint = ui.region.copy(ui.gpa, p.hint.now) orelse {
        ui.fail(error.OutOfMemory);
        return said;
    };
    p.hint = .{ .later = hint };
    const face = ui.fonts.get(p.style.face);
    const node: layout.Node = .{ .w = options.width, .content = .{
        .w = t.field_width,
        .min_w = @min(t.field_width, 2 * (p.pad + h)),
        .h = h,
        .baseline = (h - face.lineHeight(p.style.size)) / 2 + face.ascent(p.style.size),
    } };
    const Later = struct {
        fn paintLater(ctx: *anyopaque, u: *Ui, area: types.Area) void {
            paint(@ptrCast(@alignCast(ctx)), u, area);
        }
    };
    flex_mod.record(ui, node, .{ .custom = .{ .ctx = f, .paint = &Later.paintLater, .scope = ui.scopeId() } });
    return said;
}

/// What `Ui.textFieldAt` does.
pub fn textFieldAt(ui: *Ui, name: []const u8, rect: draw.Rect, f: *TextField, options: Options) Said {
    const said = act(ui, name, f, &options);
    paint(f, ui, .{ .rect = rect, .key = f.plan.id ^ words_domain << 1 });
    return said;
}

/// Takes what the person did since the last build, and notes what to paint.
///
/// Places are mapped as the frame on screen shows them: that is what the pointer was aimed at.
fn act(ui: *Ui, name: []const u8, f: *TextField, options: *const Options) Said {
    const st = ui.claim(id_mod.of(ui.scopeId(), options.key orelse name), .text, name) orelse return .{};
    const id = st.id;
    const enabled = options.enabled and !st.shared;
    f.plan = .{
        .id = id,
        .state = ui.indexOf(st),
        .enabled = enabled,
        .style = options.style orelse .{ .face = ui.faces.body, .size = ui.theme.body.size },
        .pad = options.pad orelse ui.theme.field_pad,
        .look = options.look orelse .of(ui.theme),
        .hint = .{ .now = options.hint },
        .dots = options.secret != null,
    };
    if (options.secret != null) f.field.hide(ui.gpa) catch {
        ui.fail(error.OutOfMemory);
        return .{};
    };
    st.enabled = enabled;
    st.focusable = enabled;
    st.drags = enabled;
    if (st.fresh) {
        f.on = false;
        f.shown = false;
        f.press = .{};
    }
    if (!enabled) {
        f.on = false;
        f.shown = false;
        f.press = .{};
        ui.letGo(id);
        return .{};
    }
    if (st.fresh and options.autofocus and ui.focus != id) {
        ui.focus = id;
        // What the app picked in it stays picked.
        f.on = true;
        // The one that had it was drawn with it.
        ui.refresh();
    }
    const eye = id ^ eye_domain;
    if (options.secret != null) {
        // A press on the eye leaves the typing where it was.
        if (ui.focus == eye and !ui.focus_visible) ui.focus = id;
        if (ui.focus != id and ui.focus != eye) f.shown = false;
        if (ui.clicked(eye)) f.shown = !f.shown;
    }
    if (ui.focus == id and !f.on and ui.focus_visible) f.field.pickAll();
    f.on = ui.focus == id;

    const at: draw.Rect = if (st.hit) |h| h.rect else .{};
    f.plan.dots = options.secret != null and !f.shown;
    const line: Line = .{ .ui = ui, .f = f, .left = at.x + f.plan.pad, .right = at.right() - endOf(&f.plan, options.secret != null, ui.mods.caps and f.on) };
    var said: Said = .{ .focused = f.on };
    const before = f.field.changes;
    const turn: writing.Turn = .{ .ui = ui, .id = id, .field = &f.field, .press = &f.press, .fresh = &f.fresh, .secret = options.secret != null };
    said.key = turn.serve(line) catch |e| blk: {
        ui.fail(e);
        break :blk null;
    };
    said.changed = f.field.changes != before;
    if (options.secret) |*words| secretEnd(ui, f, eye, words);
    return said;
}

/// What is at the end of a password field: the eye, and the sign for Caps Lock.
fn secretEnd(ui: *Ui, f: *TextField, id: Id, words: *const Secret) void {
    const p = &f.plan;
    p.dots = !f.shown;
    p.caps = f.on and ui.mods.caps and ui.window_focused;
    if (p.caps and f.text().len == 0) p.hint = .{ .now = words.caps };
    p.eye = .{ .id = id };
    // Tips and menus asked for next are the field's.
    const last = ui.menus.last;
    defer ui.menus.last = last;
    const st = ui.claim(id, .toggle, words.show) orelse return;
    st.enabled = true;
    st.focusable = true;
    st.checked = f.shown;
    const holds = ui.holds().on(id, true);
    p.eye = .{
        .id = id,
        .state = ui.indexOf(st),
        .lit = holds.hovered or holds.held,
        .ring = ui.focus == id and ui.focus_visible and ui.window_focused,
    };
    ui.tip(if (f.shown) words.hide else words.show);
}

/// How much of the words can be seen in `room`: the caret after them has its place too.
fn seen(room: f32) f32 {
    return @max(room - caret_width, 0);
}

/// From where the words end to the field's edge.
fn endOf(p: *const Plan, secret: bool, caps: bool) f32 {
    if (!secret) return p.pad;
    return eye_side + eye_wide + eye_side + if (caps) sign + eye_side else 0;
}

/// The places in a line of letters, or of dots. Both count from the line's start, in logical pixels.
const Places = union(enum) {
    letters,
    /// How far from one dot to the next.
    dots: f32,

    fn of(ui: *const Ui, p: *const Plan) Places {
        return if (p.dots) .{ .dots = @max(ui.info.scale.onPixel(p.style.size * dot_step), 1) } else .letters;
    }
};

/// How many letters `words` is, and before which of them the byte `at` is.
fn count(words: []const u8, at: usize) struct { usize, usize } {
    var it: text.field.Letters = .{ .s = words };
    var n: usize = 0;
    var before: usize = 0;
    while (it.next()) |end| {
        n += 1;
        if (end <= at) before = n;
    }
    return .{ n, before };
}

/// Where the letter `n` of `words` begins.
fn nth(words: []const u8, n: usize) usize {
    var it: text.field.Letters = .{ .s = words };
    var at: usize = 0;
    for (0..n) |_| at = it.next() orelse return words.len;
    return at;
}

/// The line as the frame on screen shows it, for the pointer.
const Line = struct {
    ui: *Ui,
    f: *TextField,
    /// Where the words may be seen, across the window.
    left: f32,
    right: f32,

    /// See `writing.Turn.serve`, like those below.
    pub fn drag(l: Line, d: drag_mod.Drag) void {
        const f = l.f;
        const p = &f.press;
        p.now = .{ d.x, d.y };
        switch (d.phase) {
            .grab => switch (p.grab(&d)) {
                1 => f.field.place(l.near(), d.mods.shift),
                2 => p.take(&f.field, f.field.wordAt(l.under())),
                else => f.field.pickAll(),
            },
            .move => if (p.held) l.reach(),
            .release, .cancel => p.held = false,
        }
    }
    pub fn key(l: Line, k: event.KeyEvent) bool {
        if (k.key == .enter) l.f.shown = false;
        return writing.editLine(&l.f.field, l.ui.gpa, k, !l.f.plan.dots and text.direction(l.f.text()) == .rtl);
    }
    pub fn aim(l: Line, _: [2]f32) void {
        l.f.field.place(l.near(), false);
    }
    pub fn wrote(_: Line) void {}
    pub fn settle(_: Line) error{OutOfMemory}!void {}

    /// Picks up to the pointer.
    fn reach(l: Line) void {
        switch (l.f.press.clicks.count) {
            1 => l.f.field.place(l.near(), true),
            2 => l.f.press.stretch(&l.f.field, l.f.field.wordAt(l.under())),
            else => {},
        }
    }

    /// The pointer in the line, logical pixels from its start: never past what can be seen.
    fn x(l: Line) f32 {
        return @min(@max(l.f.press.now[0], l.left), @max(l.right, l.left)) - l.left + l.f.painted;
    }
    fn near(l: Line) usize {
        return switch (Places.of(l.ui, &l.f.plan)) {
            .letters => text.caret.near(l.ui.fonts, l.f.plan.style, l.f.text(), l.x()),
            .dots => |step| nth(l.f.text(), @trunc(@max(l.x() / step + 0.5, 0))),
        };
    }
    fn under(l: Line) usize {
        return switch (Places.of(l.ui, &l.f.plan)) {
            .letters => text.caret.under(l.ui.fonts, l.f.plan.style, l.f.text(), l.x()),
            .dots => |step| nth(l.f.text(), @trunc(@max(l.x() / step, 0))),
        };
    }

    /// Moves the text along while the pointer is held beyond an end with more to see there.
    pub fn pullAlong(l: Line) void {
        const f = l.f;
        const p = &f.press;
        const over = if (p.now[0] < l.left) p.now[0] - l.left else @max(p.now[0] - l.right, 0);
        const all = switch (Places.of(l.ui, &f.plan)) {
            .letters => text.measure(l.ui.fonts, f.plan.style, f.text()),
            .dots => |step| step * @as(f32, @floatFromInt(count(f.text(), 0)[0])),
        };
        const most = @max(all - seen(l.right - l.left), 0);
        // Painted on whole pixels it may stop a part of one short of the end.
        const pixel = 1 / l.ui.info.scale.factor();
        if (!p.held or p.clicks.count > 2 or over == 0 or (if (over < 0) f.shift <= 0 else f.shift >= most - pixel)) {
            p.pulled = 0;
            return;
        }
        const by = p.pullBy(l.ui, over);
        if (by == 0) return;
        f.shift = @min(@max(f.shift + by, 0), most);
        f.painted = f.shift;
        l.reach();
    }
};

/// Draws it in its place: from here on input finds it there.
fn paint(f: *TextField, ui: *Ui, area: types.Area) void {
    ui.placeState(f.plan.state, area.rect);
    if (f.plan.eye) |e| ui.placeState(e.state, eyeAt(area.rect));
    paintAll(f, ui, area) catch ui.fail(error.OutOfMemory);
}

fn eyeAt(rect: draw.Rect) draw.Rect {
    const h = @min(eye_wide - eye_low, rect.h);
    return .{ .x = rect.right() - eye_side - eye_wide, .y = rect.y + (rect.h - h) / 2, .w = eye_wide, .h = h };
}

fn paintAll(f: *TextField, ui: *Ui, area: types.Area) error{OutOfMemory}!void {
    const p = &f.plan;
    const l = &p.look;
    const list = &ui.list;
    const rect = area.rect;
    const shows: f32 = if (p.enabled) 1 else ui.theme.disabled_fill;
    const typing = f.on and ui.window_focused;

    try list.element(area.key);
    try writing.box(list, rect, l, typing, shows);

    const scale = ui.info.scale;
    const face = ui.fonts.get(p.style.face);
    const high = face.lineHeight(p.style.size);
    const top = rect.y + (rect.h - high) / 2;
    const left = rect.x + p.pad;
    const room = @max(rect.w - p.pad - endOf(p, f.field.secret and p.eye != null, p.caps), 0);
    const words = f.text();
    const picked = f.field.range();

    // Where the caret is, and how wide it all is, in one walk.
    const places: Places = .of(ui, p);
    var x: f32 = 0;
    var all: f32 = 0;
    switch (places) {
        .letters => {
            var stops: text.caret.Stops = .init(ui.fonts, p.style, words);
            while (stops.next()) |s| {
                if (s.at <= f.field.caret) x = s.x;
            }
            all = stops.width();
        },
        .dots => |step| {
            const n, const before = count(words, f.field.caret);
            x = step * @as(f32, @floatFromInt(before));
            all = step * @as(f32, @floatFromInt(n));
        },
    }

    // The caret in sight, and no room left empty at the end that words could fill. While the pointer pulls the text
    // along, only that says how fast: bringing the next letter or word into sight as well would add to it at each frame.
    if (f.on) {
        const see = seen(room);
        if (f.press.pulled == 0) f.shift = @max(@min(f.shift, x), x - see);
        f.shift = @min(f.shift, @max(all - see, 0));
    } else f.shift = 0;
    // On a whole device pixel, so that the letters look the same wherever they stand.
    f.painted = scale.onPixel(f.shift);
    const start = left - f.painted;

    if (p.eye) |e| {
        try list.element(area.key ^ eye_domain);
        try paintEnd(list, ui, p, eyeAt(rect), e.lit, e.ring, f.shown, shows);
    }
    try list.element(area.key ^ words_domain);
    // Room for the caret at either end, and for a letter that leans out.
    try list.pushClip(.{ .x = left - 1, .y = rect.y, .w = room + 2, .h = rect.h });
    defer list.popClip() catch ui.fail(error.OutOfMemory);
    if (f.on and picked[0] != picked[1]) {
        const back = if (ui.window_focused) l.picked else l.picked.fade(writing.picked_away);
        var marks: text.caret.Marks = .init(ui.fonts, p.style, words, picked);
        var dots: ?[2]f32 = switch (places) {
            .letters => null,
            .dots => |step| .{ step * @as(f32, @floatFromInt(count(words, picked[0])[1])), step * @as(f32, @floatFromInt(count(words, picked[1])[1])) },
        };
        while (if (places == .letters) marks.next() else dots) |m| : (dots = null)
            try list.box(.fromCorners(scale.onPixel(start + m[0]), scale.onPixel(top), scale.onPixel(start + m[1]), scale.onPixel(top + high)), .{ .radius = 2, .exponent = draw.circle_exponent, .fill = back }, null);
    }
    if (words.len == 0) {
        const hint = switch (p.hint) {
            .now => |s| s,
            .later => |s| ui.region.bytesOf(s),
        };
        if (hint.len > 0) _ = try text.addText(list, ui.fonts, p.style, left, top, if (p.enabled) l.hint else ui.theme.disabled_text, hint, room);
    } else if (places == .dots) {
        const step = places.dots;
        // As even as the letters' places: on whole device pixels.
        const size = @max(scale.onPixel(p.style.size * dot_size), scale.fromDevice(2));
        const y = scale.onPixel(rect.y + (rect.h - size) / 2);
        const n: usize = @trunc(@round(all / step));
        const first: usize = @trunc(@max(f.painted / step - 1, 0));
        for (first..@min(n, first + 2 + @as(usize, @trunc(room / step + 1)))) |i| {
            const at = scale.onPixel(start + step * @as(f32, @floatFromInt(i)) + (step - size) / 2);
            try list.box(.{ .x = at, .y = y, .w = size, .h = size }, .{ .radius = size / 2, .exponent = draw.circle_exponent, .fill = if (p.enabled) l.text else ui.theme.disabled_text }, null);
        }
    } else {
        _ = try text.render.addMeasured(list, ui.fonts, p.style, start, top, if (p.enabled) l.text else ui.theme.disabled_text, words, all, null);
    }
    if (typing and picked[0] == picked[1]) try writing.caret(list, scale, start + x, top, top + high, l.text);
}

/// The eye, crossed out while the letters can be read, and an arrow for Caps Lock before it.
fn paintEnd(list: *draw.List, ui: *const Ui, p: *const Plan, r: draw.Rect, lit: bool, ring: bool, shown: bool, shows: f32) error{OutOfMemory}!void {
    const l = &p.look;
    if (lit) try list.box(r, .{ .radius = ui.theme.radius, .exponent = ui.theme.exponent, .fill = l.text.withAlpha(eye_lit) }, null);
    const ink = (if (lit) l.text else l.hint).fade(shows);
    const style: draw.canvas.PathStyle = .{ .stroke = ink, .stroke_width = ui.theme.symbol_line };
    const box: draw.Rect = .{ .x = r.x + (r.w - sign) / 2, .y = r.y + (r.h - sign) / 2, .w = sign, .h = sign };
    try list.svg(box, .{ 16, 16 }, if (shown)
        "M1.5 8c1.5-2.9 3.8-4.4 6.5-4.4s5 1.5 6.5 4.4c-1.5 2.9-3.8 4.4-6.5 4.4s-5-1.5-6.5-4.4ZM10.1 8a2.1 2.1 0 1 1-4.2 0a2.1 2.1 0 1 1 4.2 0ZM3 13.5l10-11"
    else
        "M1.5 8c1.5-2.9 3.8-4.4 6.5-4.4s5 1.5 6.5 4.4c-1.5 2.9-3.8 4.4-6.5 4.4s-5-1.5-6.5-4.4ZM10.1 8a2.1 2.1 0 1 1-4.2 0a2.1 2.1 0 1 1 4.2 0Z", style);
    if (p.caps) try list.svg(.{ .x = r.x - eye_side - sign, .y = box.y, .w = sign, .h = sign }, .{ 16, 16 }, "M8 2.5l5 5.3h-2.6v2.7h-4.8v-2.7h-2.6ZM5.6 13.3h4.8", .{ .stroke = l.text.fade(shows), .stroke_width = ui.theme.symbol_line });
    if (ring) try list.box(r, .{ .radius = ui.theme.radius, .exponent = ui.theme.exponent, .fill = .transparent, .border = .{ .width = ui.theme.focus_width, .color = ui.theme.focus } }, null);
}
