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
//! Its id is its name in the current scope, or `Options.key`. Queries: `Ui.find(.text, name)`.
//! `text.Field` is the line without looks and pointer, for an app that draws its own.

const std = @import("std");
const draw = @import("draw");
const text = @import("text");
const ui_mod = @import("ui.zig");
const id_mod = @import("id.zig");
const event = @import("event.zig");
const theme_mod = @import("theme.zig");
const flex_mod = @import("flex.zig");
const layout = @import("layout.zig");

const Ui = ui_mod.Ui;
const Words = text.Field;
const Id = id_mod.Id;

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

/// What the pointer does in it.
const Press = struct {
    held: bool = false,
    /// 1 to 3: letters, words, everything.
    clicks: u8 = 0,
    /// When and where the last click began.
    at: u64 = 0,
    from: [2]f32 = .{ 0, 0 },
    /// Where the pointer is now, across.
    x: f32 = 0,
    /// The word a double click picked.
    word: [2]usize = .{ 0, 0 },
    /// The last frame it pulled the text along; 0: it doesn't.
    pulled: u64 = 0,
};

/// What it is painted from, once it has its place.
const Plan = struct {
    state: ?u32 = null,
    enabled: bool = true,
    style: text.Style = .{},
    pad: f32 = 0,
    look: Look = .{},
    /// Kept in the region's bytes, or the app's own when it is painted at once.
    hint: union(enum) { now: []const u8, later: flex_mod.Span } = .{ .now = "" },
};

/// The colours and corners of a text field.
pub const Look = struct {
    /// The words, and the caret.
    text: draw.Color = .transparent,
    /// The hint.
    hint: draw.Color = .transparent,
    /// Behind what is picked.
    picked: draw.Color = .transparent,
    /// The box. Transparent for none: the app draws its own.
    fill: draw.Color = .transparent,
    edge: draw.Border = .{},
    /// The edge while typing goes there.
    edge_on: draw.Border = .{},
    radius: f32 = 0,
    exponent: f32 = draw.g2_exponent,

    /// The theme's.
    pub fn of(t: *const theme_mod.Theme) Look {
        return .{
            .text = t.text,
            .hint = t.dim,
            .picked = t.primary.fill.withAlpha(0.45),
            .fill = t.normal.fill,
            .edge = .{ .width = 1, .color = t.track.border },
            .edge_on = .{ .width = t.focus_width, .color = t.focus },
            .radius = t.radius,
            .exponent = t.exponent,
        };
    }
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
    width: ui_mod.Size = .fit,
    /// The font and size of the words; null for the theme's.
    style: ?text.Style = null,
    /// Space between its edge and the words; null for the theme's.
    pad: ?f32 = null,
    /// Its colours and corners; null for the theme's. Start from `Look.of(ui.theme)`.
    look: ?Look = null,
};

/// What the person did with it since the last build.
pub const Said = struct {
    /// The words are others now.
    changed: bool = false,
    /// Typing goes there.
    focused: bool = false,
    /// A key it has no use for: Enter, Escape, Up or Down. One at a time, in order with what is typed: what comes
    /// after it waits for the next build.
    key: ?event.KeyEvent = null,

    /// Enter was pressed, not held.
    pub fn entered(s: Said) bool {
        return s.pressed(.enter);
    }

    /// This key was pressed, not held.
    pub fn pressed(s: Said, key: event.Key) bool {
        const k = s.key orelse return false;
        return k.key == key and !k.repeat;
    }
};

/// What the clipboard is asked for, and what came of it.
pub const Clip = struct {
    /// What a field wants.
    pub const Wish = union(enum) {
        /// These words are to be on the clipboard.
        copy: []const u8,
        /// Bring what is there (`Ui.paste`).
        paste,
    };

    wants: enum { nothing, copy, paste } = .nothing,
    /// Who asked to paste.
    field: Id = 0,
    words: std.ArrayList(u8) = .empty,
    /// What was pasted is in `pasted`.
    arrived: bool = false,
    pasted: std.ArrayList(u8) = .empty,

    /// Frees its memory.
    pub fn deinit(c: *Clip, gpa: std.mem.Allocator) void {
        c.words.deinit(gpa);
        c.pasted.deinit(gpa);
        c.* = undefined;
    }

    /// A new frame: a wish nobody took is forgotten, and so is what a field has pasted.
    pub fn begin(c: *Clip, gpa: std.mem.Allocator) void {
        c.wants = .nothing;
        if (c.words.capacity > 0) c.words.clearAndFree(gpa);
        if (!c.arrived and c.pasted.capacity > 0) c.pasted.clearAndFree(gpa);
    }

    /// See `Ui.takeClip`.
    pub fn take(c: *Clip) ?Wish {
        defer c.wants = .nothing;
        return switch (c.wants) {
            .nothing => null,
            .copy => .{ .copy = c.words.items },
            .paste => .paste,
        };
    }

    /// See `Ui.paste`.
    pub fn bring(c: *Clip, gpa: std.mem.Allocator, words: []const u8) error{OutOfMemory}!void {
        c.pasted.clearRetainingCapacity();
        try c.pasted.appendSlice(gpa, words);
        c.arrived = true;
    }

    /// See `Ui.takePasted`.
    pub fn pastedInto(c: *Clip, id: Id) ?[]const u8 {
        if (!c.arrived or c.field != id) return null;
        c.arrived = false;
        return c.pasted.items;
    }

    /// The field that asked is gone.
    pub fn drop(c: *Clip) void {
        c.arrived = false;
    }

    fn copy(c: *Clip, gpa: std.mem.Allocator, words: []const u8) bool {
        c.words.clearRetainingCapacity();
        c.words.appendSlice(gpa, words) catch return false;
        c.wants = .copy;
        return true;
    }
};

/// Two presses this close to each other, in time and place, are a double click: what GTK and Qt take.
pub const double_ns: u64 = 400 * std.time.ns_per_ms;
/// See `double_ns`: logical pixels, across and down.
pub const double_px: f32 = 5;
/// How fast the text comes along with a pointer held beyond an end: logical pixels a second for each one it is
/// beyond, and the least.
const pull: f32 = 10;
const pull_least: f32 = 60;

/// The words are painted under the widget's paint key mixed with this.
const words_domain: u64 = 0x7465_7874_0000_0001;

/// What a key does to a line of text. True: it was for the line, also when nothing changed. False: it means
/// something to someone else (Enter, Escape, Up, Down, the clipboard's), or nothing.
pub fn edit(f: *text.Field, gpa: std.mem.Allocator, k: event.KeyEvent) bool {
    if (!k.down or k.mods.alt or k.mods.super) return false;
    const step: text.field.Step = if (k.mods.ctrl) .word else .letter;
    // Where the line runs from the right, as Arabic does, what comes next is on the left.
    const turned = text.direction(f.text()) == .rtl;
    switch (k.key) {
        .left => f.move(if (turned) .on else .back, step, k.mods.shift),
        .right => f.move(if (turned) .back else .on, step, k.mods.shift),
        .home => f.move(.back, .all, k.mods.shift),
        .end => f.move(.on, .all, k.mods.shift),
        .backspace => f.erase(gpa, .back, step),
        .delete => f.erase(gpa, .on, step),
        .select_all => f.pickAll(),
        .undo => _ = f.undo(gpa),
        .redo => _ = f.redo(gpa),
        else => return false,
    }
    return true;
}

/// What `Ui.textField` does.
pub fn textField(ui: *Ui, name: []const u8, f: *TextField, options: Options) Said {
    const t = ui.theme;
    const said = act(ui, name, f, &options);
    const p = &f.plan;
    const h = t.control_height;
    if (!ui.flexible()) {
        const room = ui.available();
        const wide = switch (options.width.rule) {
            .fit => @min(t.field_width, room),
            .grow => room,
            .fixed => |v| v,
            .percent => |part| part * room,
        };
        const key = ui.placeKey();
        paint(f, ui, .{ .rect = ui.place(@min(@max(wide, options.width.min), options.width.max), h), .key = key });
        return said;
    }
    p.hint = .{ .later = ui.region.copy(ui.gpa, options.hint) orelse {
        ui.fail(error.OutOfMemory);
        return said;
    } };
    const face = ui.fonts.get(p.style.face);
    const node: layout.Node = .{ .w = options.width, .content = .{
        .w = t.field_width,
        .min_w = @min(t.field_width, 2 * (p.pad + h)),
        .h = h,
        .baseline = (h - face.lineHeight(p.style.size)) / 2 + face.ascent(p.style.size),
    } };
    const Later = struct {
        fn paintLater(ctx: *anyopaque, u: *Ui, area: ui_mod.Area) void {
            paint(@ptrCast(@alignCast(ctx)), u, area);
        }
    };
    flex_mod.record(ui, node, .{ .custom = .{ .ctx = f, .paint = &Later.paintLater, .scope = ui.scopeId() } });
    return said;
}

/// What `Ui.textFieldAt` does.
pub fn textFieldAt(ui: *Ui, name: []const u8, rect: draw.Rect, f: *TextField, options: Options) Said {
    const said = act(ui, name, f, &options);
    paint(f, ui, .{ .rect = rect, .key = id_mod.of(ui.scopeId(), options.key orelse name) ^ words_domain << 1 });
    return said;
}

/// Takes what the person did since the last build, and notes what to paint.
///
/// Places are mapped as the frame on screen shows them: that is what the pointer was aimed at.
fn act(ui: *Ui, name: []const u8, f: *TextField, options: *const Options) Said {
    const id = id_mod.of(ui.scopeId(), options.key orelse name);
    f.plan = .{
        .enabled = options.enabled,
        .style = options.style orelse .{ .face = ui.faces.body, .size = ui.theme.body.size },
        .pad = options.pad orelse ui.theme.field_pad,
        .look = options.look orelse .of(ui.theme),
        .hint = .{ .now = options.hint },
    };
    const st = ui.claim(id, .text, name) orelse return .{};
    f.plan.state = @intCast((@intFromPtr(st) - @intFromPtr(ui.states.items.ptr)) / @sizeOf(ui_mod.WidgetState));
    st.enabled = options.enabled;
    st.focusable = options.enabled;
    st.drags = options.enabled;
    if (st.fresh) {
        f.on = false;
        f.press = .{};
    }
    if (!options.enabled) {
        f.on = false;
        f.press = .{};
        ui.forgetSlider(id);
        return .{};
    }
    if (st.fresh and options.autofocus and ui.focus != id) {
        ui.focus = id;
        // What the app picked in it stays picked.
        f.on = true;
        // The one that had it was drawn with it.
        ui.refresh();
    }
    if (ui.focus == id and !f.on and ui.focus_visible) f.field.pickAll();
    f.on = ui.focus == id;

    const at: draw.Rect = if (st.hit) |h| h.rect else .{};
    const line: Line = .{ .ui = ui, .f = f, .left = at.x + f.plan.pad, .right = at.right() - f.plan.pad };
    var said: Said = .{ .focused = f.on };
    const before = f.field.changes;
    if (ui.takePasted(id)) |words| f.field.paste(ui.gpa, words);
    // One wish at a time, so that each finds the clipboard as the last one left it.
    while (ui.clip.wants == .nothing) switch (ui.fieldInput(id) orelse break) {
        .drag => |d| line.drag(d),
        .typed => |typed| {
            // Two clicks with something typed in between are two.
            if (!f.press.held) f.press.clicks = 0;
            switch (typed) {
                .text => |words| f.field.put(ui.gpa, words),
                .key => |k| if (!edit(&f.field, ui.gpa, k)) switch (k.key) {
                    .copy, .cut => if (f.field.picked().len > 0) {
                        if (ui.clip.copy(ui.gpa, f.field.picked()) and k.key == .cut) f.field.put(ui.gpa, "");
                    },
                    .paste => {
                        ui.clip.wants = .paste;
                        ui.clip.field = id;
                    },
                    else => {
                        said.key = k;
                        break;
                    },
                },
            }
        },
    };
    line.pullAlong();
    said.changed = f.field.changes != before;
    return said;
}

/// The line as the frame on screen shows it, for the pointer.
const Line = struct {
    ui: *Ui,
    f: *TextField,
    /// Where the words may be seen, across the window.
    left: f32,
    right: f32,

    fn drag(l: Line, d: @import("drag.zig").Drag) void {
        const f = l.f;
        const p = &f.press;
        p.x = d.x;
        switch (d.phase) {
            .grab => {
                const again = d.timed and p.clicks > 0 and !d.mods.shift and d.at -| p.at <= double_ns and
                    @abs(d.x - p.from[0]) <= double_px and @abs(d.y - p.from[1]) <= double_px;
                p.* = .{
                    .held = true,
                    .clicks = if (again) p.clicks % 3 + 1 else 1,
                    .at = d.at,
                    .from = .{ d.x, d.y },
                    .x = d.x,
                };
                switch (p.clicks) {
                    1 => f.field.place(l.near(), d.mods.shift),
                    2 => {
                        p.word = f.field.wordAt(l.under());
                        f.field.place(p.word[0], false);
                        f.field.place(p.word[1], true);
                    },
                    else => f.field.pickAll(),
                }
            },
            .move => if (p.held) l.reach(),
            .release, .cancel => p.held = false,
        }
    }

    /// Picks up to the pointer.
    fn reach(l: Line) void {
        const f = l.f;
        const p = &f.press;
        switch (p.clicks) {
            1 => f.field.place(l.near(), true),
            2 => {
                const word = f.field.wordAt(l.under());
                const back = word[0] < p.word[0];
                f.field.place(if (back) p.word[1] else p.word[0], false);
                f.field.place(if (back) word[0] else @max(word[1], p.word[1]), true);
            },
            else => {},
        }
    }

    /// The pointer in the line, logical pixels from its start: never past what can be seen.
    fn x(l: Line) f32 {
        return @min(@max(l.f.press.x, l.left), @max(l.right, l.left)) - l.left + l.f.painted;
    }
    fn near(l: Line) usize {
        return text.caret.near(l.ui.fonts, l.f.plan.style, l.f.text(), l.x());
    }
    fn under(l: Line) usize {
        return text.caret.under(l.ui.fonts, l.f.plan.style, l.f.text(), l.x());
    }

    /// Moves the text along while the pointer is held beyond an end with more to see there.
    fn pullAlong(l: Line) void {
        const f = l.f;
        const p = &f.press;
        const over = if (p.x < l.left) p.x - l.left else @max(p.x - l.right, 0);
        const most = @max(text.measure(l.ui.fonts, f.plan.style, f.text()) + caret_width - (l.right - l.left), 0);
        // Painted on whole pixels it may stop a part of one short of the end.
        const pixel = 1 / l.ui.info.scale.factor();
        if (!p.held or p.clicks > 2 or over == 0 or (if (over < 0) f.shift <= 0 else f.shift >= most - pixel)) {
            p.pulled = 0;
            return;
        }
        const now = l.ui.info.now;
        if (p.pulled != 0) {
            // After a frame that took long it goes on, and doesn't jump.
            const s = @as(f32, @floatFromInt(@min(now -| p.pulled, 50 * std.time.ns_per_ms))) / std.time.ns_per_s;
            const speed = std.math.copysign(@max(@abs(over) * pull, pull_least), over);
            f.shift = @min(@max(f.shift + speed * s, 0), most);
            f.painted = f.shift;
            l.reach();
        }
        p.pulled = now;
        l.ui.request(.frame);
    }
};

/// Logical pixels: one device pixel on a usual screen, two on a sharp one.
const caret_width: f32 = 1;

/// Draws it in its place: from here on input finds it there.
fn paint(f: *TextField, ui: *Ui, area: ui_mod.Area) void {
    if (f.plan.state) |i| {
        const st = &ui.states.items[i];
        st.rect = area.rect;
        st.order = ui.next_order;
        ui.next_order += 1;
        ui.drawn(st);
    }
    paintAll(f, ui, area) catch ui.fail(error.OutOfMemory);
}

fn paintAll(f: *TextField, ui: *Ui, area: ui_mod.Area) error{OutOfMemory}!void {
    const p = &f.plan;
    const l = &p.look;
    const list = &ui.list;
    const rect = area.rect;
    const shows: f32 = if (p.enabled) 1 else ui.theme.disabled_fill;
    const typing = f.on and ui.window_focused;

    try list.element(area.key);
    var edge = if (typing) l.edge_on else l.edge;
    edge.color = edge.color.fade(shows);
    if (!l.fill.isClear() or edge.width > 0)
        try list.box(rect, .{ .radius = l.radius, .exponent = l.exponent, .fill = l.fill.fade(shows), .border = edge }, null);

    const scale = ui.info.scale;
    const face = ui.fonts.get(p.style.face);
    const high = face.lineHeight(p.style.size);
    const top = rect.y + (rect.h - high) / 2;
    const left = rect.x + p.pad;
    const room = @max(rect.w - 2 * p.pad, 0);
    const words = f.text();
    const picked = f.field.range();

    // Where the caret is, and how wide it all is, in one walk.
    var x: f32 = 0;
    var stops: text.caret.Stops = .init(ui.fonts, p.style, words);
    while (stops.next()) |s| {
        if (s.at <= f.field.caret) x = s.x;
    }
    const all = stops.width();

    // The caret in sight, and no room left empty at the end that words could fill. While the pointer pulls the text
    // along, only that says how fast: bringing the next letter or word into sight as well would add to it at each frame.
    if (f.on) {
        const see = @max(room - caret_width, 0);
        if (f.press.pulled == 0) f.shift = @max(@min(f.shift, x), x - see);
        f.shift = @min(f.shift, @max(all - see, 0));
    } else f.shift = 0;
    // On a whole device pixel, so that the letters look the same wherever they stand.
    f.painted = sharp(scale, f.shift);
    const start = left - f.painted;

    try list.element(area.key ^ words_domain);
    // Room for the caret at either end, and for a letter that leans out.
    try list.pushClip(.{ .x = left - 1, .y = rect.y, .w = room + 2, .h = rect.h });
    defer list.popClip() catch ui.fail(error.OutOfMemory);
    if (f.on and picked[0] != picked[1]) {
        const back = if (ui.window_focused) l.picked else l.picked.fade(0.5);
        var marks: text.caret.Marks = .init(ui.fonts, p.style, words, picked);
        while (marks.next()) |m|
            try list.box(.fromCorners(sharp(scale, start + m[0]), sharp(scale, top), sharp(scale, start + m[1]), sharp(scale, top + high)), .{ .radius = 2, .exponent = draw.circle_exponent, .fill = back }, null);
    }
    if (words.len == 0) {
        const hint = switch (p.hint) {
            .now => |s| s,
            .later => |s| ui.region.bytesOf(s),
        };
        if (hint.len > 0) _ = try text.addText(list, ui.fonts, p.style, left, top, if (p.enabled) l.hint else ui.theme.disabled_text, hint, room);
    } else {
        _ = try text.render.addMeasured(list, ui.fonts, p.style, start, top, if (p.enabled) l.text else ui.theme.disabled_text, words, all, null);
    }
    if (typing and picked[0] == picked[1]) {
        const at = sharp(scale, start + x);
        const wide = scale.fromDevice(@intFromFloat(scale.line(caret_width)));
        try list.box(.fromCorners(at, sharp(scale, top), at + wide, sharp(scale, top + high)), .{ .fill = l.text }, null);
    }
}

/// The nearest place between two device pixels.
fn sharp(scale: draw.Scale, v: f32) f32 {
    return scale.fromDevice(@intFromFloat(@round(scale.device(v))));
}
