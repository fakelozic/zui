//! `Ui`: the immediate-mode core. The app describes the screen from its own state every frame;
//! `Ui` keeps only the small state widgets need between frames (hover, press, focus, fades),
//! keyed by id (docs/decisions/0001-immediate-mode.md, 0005-widget-ids.md).
//!
//! **A frame.** `beginFrame`, then the app's view (`column`, `label`, `button`...), then
//! `endFrame`, which gives the frame's `draw.List` and the device rectangles that changed since
//! the last frame. Nothing here touches pixels or a window: a platform adapter (`zui.run`, the
//! test harness) replays the list.
//!
//! **Input** is taken as it comes (`input`), between frames, and matched against the frame on
//! screen: the last finished frame's rectangles, topmost first. That is what the person saw
//! when they clicked (research 2026-12-09 §2). A button press captures the pointer; the click
//! counts on release over the same button, and a release elsewhere, a cancel, or Escape drops
//! it. Each click activates exactly once: `button` returns true in the next frame that builds
//! that button, and a second click that came before it is kept for the frame after.
//! `input` says whether a frame is needed: a pointer moving over nothing changes nothing, so an
//! idle window stays asleep.
//!
//! **Focus** is an id. Tab and Shift+Tab move it in build order, wrapping; Enter activates the
//! focused button on key down, Space presses it and activates on release (repeats never
//! activate). A click focuses a button without showing the ring; the ring shows once the
//! keyboard is used, and hides while the window doesn't have keyboard focus.
//!
//! **Layout** is one pass for now: a `column` or `row` places each child after the last, with
//! padding and gaps, and a column can align its children start, centre or end across. The
//! two-pass layout tree of PLAN.md §4.4 (fit, grow, min and max) comes with the later widgets;
//! this API stays.
//!
//! **Damage** is automatic: each widget's commands form one `draw.List` element, keyed by its id
//! (or, for text with no id, by its place in its parent), and `draw.Damage` compares them with
//! the last frame's.
//!
//! **Memory.** Everything grows to a high-water mark (the widget table, the draw list, the damage
//! tracker) and is reused; steady frames allocate nothing (tested). A widget call can't fail:
//! the first error of a frame (out of memory, a duplicate id, an unclosed container) is kept and
//! returned by `endFrame`.

const std = @import("std");
const draw = @import("draw");
const text = @import("text");
const id_mod = @import("id.zig");
const theme_mod = @import("theme.zig");
const event_mod = @import("event.zig");
const feel_mod = @import("feel.zig");
const button_mod = @import("button.zig");

const Id = id_mod.Id;
const Theme = theme_mod.Theme;
const Event = event_mod.Event;

/// What a frame can fail with.
pub const Error = error{
    OutOfMemory,
    /// Two widgets in one frame have the same id: give one a `.key`, or put a loop's rows in
    /// `scope`s. `Ui.duplicate` names the label. Only safe builds (Debug, ReleaseSafe) report it;
    /// others draw the second widget without state and go on.
    DuplicateId,
    /// Containers and scopes nest deeper than `max_depth`.
    TooDeep,
    /// An `end` without a container or scope to close, or a frame ended with one still open.
    Unbalanced,
    /// `endFrame` without `beginFrame`.
    NoFrame,
};

/// How deep containers and scopes nest.
pub const max_depth = 32;
/// How many different widgets can have clicks waiting at once.
pub const max_pending = 8;
/// Frames a widget's state is kept after it was last built.
pub const keep_frames = 3;

/// What a stateful widget is, for queries (tests now, a screen reader later).
pub const Role = enum {
    /// A push button.
    button,
};

/// How a `Ui` starts.
pub const Options = struct {
    /// The fonts text is drawn with. Must outlive the `Ui`.
    fonts: *const text.Fonts,
    /// The look. Must outlive the `Ui`; call `invalidate` after changing it.
    theme: *const Theme = &Theme.dark,
    /// Animate hover and press. False (reduced motion) shows each state at once.
    motion: bool = true,
};

/// The frame being built: its size, scale and time.
pub const FrameInfo = struct {
    /// The window's size in logical pixels.
    size: [2]u32,
    /// The scale it is drawn at.
    scale: draw.Scale = .one,
    /// Now, in monotonic ns (`zui.os.sys.monoNs()`, or a test's clock). One reading per frame.
    now: u64,
};

/// What a finished frame gives the platform.
pub const Output = struct {
    /// The frame's commands. Valid until the next `beginFrame`.
    list: *const draw.List,
    /// What changed since the last frame, in device pixels of a buffer of the frame's size and
    /// scale. Add it to the surface's damage before taking a buffer.
    damage: draw.Region,
    /// A hover or press is still fading: build another frame when the display is ready for one
    /// (`Surface.animate(true)`), until this is false.
    animating: bool,
};

/// Alignment across a column.
pub const Align = enum { start, center, end };

/// How a `column` or `row` places its children.
pub const Container = struct {
    /// Space inside its edges, logical pixels.
    pad: f32 = 0,
    /// Space between children.
    gap: f32 = 0,
    /// Where children sit across a column (a row places them at its top).
    @"align": Align = .start,
};

/// A stateful widget as the frame on screen shows it: what a query finds.
pub const Node = struct {
    /// Its id.
    id: Id,
    /// What it is.
    role: Role,
    /// Where it is, logical pixels.
    rect: draw.Rect,
    /// It reacts to input.
    enabled: bool,
    /// It has keyboard focus.
    focused: bool,
    /// The pointer is over it.
    hovered: bool,
    /// It is held down (pointer or Space).
    pressed: bool,

    /// Its centre: where a test clicks it.
    pub fn center(n: Node) [2]f32 {
        return .{ n.rect.x + n.rect.w / 2, n.rect.y + n.rect.h / 2 };
    }
};

/// One widget's state between frames.
pub const WidgetState = struct {
    id: Id,
    role: Role,
    /// The visible label's hash, for `find`.
    label_hash: u64,
    /// Where it was placed in the frame it was last built in.
    rect: draw.Rect = .{},
    /// Its place in that frame's build order: focus order, and topmost for hit tests.
    order: u32 = 0,
    /// The frame it was last built in.
    seen: u64 = 0,
    focusable: bool = false,
    enabled: bool = true,
    /// How far its hover and press show.
    feel: feel_mod.Feel = .{},
};

const Click = struct { id: Id, count: u8 };

const Open = struct {
    kind: enum { column, row, scope },
    /// The id scope inside.
    scope: Id,
    /// The paint-key scope of children with no id.
    key: u64,
    /// The content box's top-left (inside the padding).
    x: f32 = 0,
    y: f32 = 0,
    /// The content width available.
    avail: f32 = 0,
    /// Used along the main axis so far, gaps included.
    main: f32 = 0,
    /// The largest extent across.
    cross: f32 = 0,
    count: u32 = 0,
    style: Container = .{},
};

/// The immediate-mode UI of one window.
pub const Ui = struct {
    gpa: std.mem.Allocator,
    /// The look.
    theme: *const Theme,
    /// The fonts.
    fonts: *const text.Fonts,
    /// Hover and press fade (false: reduced motion).
    motion: bool,
    /// This frame's commands.
    list: draw.List,
    /// Compares each frame's commands with the last.
    damage: draw.Damage,
    /// Widget states, in no particular order.
    states: std.ArrayList(WidgetState) = .empty,
    /// Where the next lookup starts: widgets come in the same order each frame.
    hint: usize = 0,

    /// The frame being built, or the last one built.
    frame_no: u64 = 0,
    /// The last finished frame: its rectangles are what input is matched against.
    shown_frame: u64 = 0,
    building: bool = false,
    info: FrameInfo = .{ .size = .{ 0, 0 }, .now = 0 },
    next_order: u32 = 0,
    stack: [max_depth]Open = undefined,
    depth: u32 = 0,
    /// Opens past `max_depth`, so their `end`s still balance.
    overflow: u32 = 0,
    /// Faces for the theme's text styles, picked at `beginFrame`.
    faces: struct { body: text.FaceId = 0, heading: text.FaceId = 0, button: text.FaceId = 0 } = .{},

    /// The pointer's position over the window; null when outside.
    pointer: ?event_mod.Point = null,
    /// The widget under the pointer in the frame on screen.
    hot: ?Id = null,
    /// The widget the pointer pressed, until the release.
    active: ?Id = null,
    /// The widget with keyboard focus.
    focus: ?Id = null,
    /// The focus ring shows (the keyboard was used since the last click).
    focus_visible: bool = false,
    /// The window has keyboard focus. True until a platform says otherwise.
    window_focused: bool = true,
    /// The widget Space is holding down.
    armed: ?Id = null,
    clicks: [max_pending]Click = undefined,
    click_len: usize = 0,
    /// A frame is needed: input changed something, or a follow-up is due.
    needs: bool = true,
    /// The last frame left a fade running.
    animating: bool = false,
    /// The frame's first error.
    err: ?Error = null,
    /// The label of the last duplicate id (cut to fit).
    duplicate_buf: [64]u8 = undefined,
    duplicate_len: usize = 0,

    /// A UI whose memory comes from `gpa`.
    pub fn init(gpa: std.mem.Allocator, options: Options) Ui {
        return .{
            .gpa = gpa,
            .theme = options.theme,
            .fonts = options.fonts,
            .motion = options.motion,
            .list = .init(gpa),
            .damage = .init(gpa),
        };
    }

    /// Frees its memory.
    pub fn deinit(ui: *Ui) void {
        ui.list.deinit();
        ui.damage.deinit();
        ui.states.deinit(ui.gpa);
        ui.* = undefined;
    }

    /// Whether a frame should be built: input changed something, a click waits, a follow-up is
    /// due, or a fade runs (build that one when the display is ready for a frame).
    pub fn needsFrame(ui: *const Ui) bool {
        return ui.needs or ui.animating;
    }

    /// Draws everything again next frame (a theme change, or new fonts).
    pub fn invalidate(ui: *Ui) void {
        ui.damage.invalidate();
        ui.needs = true;
    }

    /// The label of the widget whose id was taken twice in the last frame (`error.DuplicateId`).
    pub fn duplicate(ui: *const Ui) []const u8 {
        return ui.duplicate_buf[0..ui.duplicate_len];
    }

    // ── input ────────────────────────────────────────────────────────────────────────────────

    /// Takes one input event, now. Returns whether it changed anything a frame would show (also
    /// kept in `needsFrame`).
    pub fn input(ui: *Ui, ev: Event) bool {
        const before = ui.needs;
        ui.needs = false;
        switch (ev) {
            .pointer_move => |pt| ui.movePointer(pt),
            .pointer_press => |pr| {
                ui.movePointer(.{ .x = pr.x, .y = pr.y });
                if (pr.button == .left) ui.press(pr.x, pr.y);
            },
            .pointer_release => |pr| {
                if (pr.button == .left) if (ui.active) |a| {
                    if (ui.hitTest(pr.x, pr.y) == a) ui.addClick(a);
                    ui.active = null;
                    ui.needs = true;
                };
                ui.movePointer(.{ .x = pr.x, .y = pr.y });
            },
            .pointer_leave => {
                // A held press stays: its release (or a cancel) still comes.
                ui.pointer = null;
                ui.rehover();
            },
            .pointer_cancel => {
                ui.pointer = null;
                if (ui.active != null) {
                    ui.active = null;
                    ui.needs = true;
                }
                ui.rehover();
            },
            .key => |k| ui.onKey(k),
            .window_focus => |in| {
                if (ui.window_focused != in) ui.needs = true;
                ui.window_focused = in;
                if (!in and ui.armed != null) {
                    ui.armed = null;
                    ui.needs = true;
                }
            },
        }
        const changed = ui.needs;
        ui.needs = before or changed;
        return changed;
    }

    fn movePointer(ui: *Ui, pt: event_mod.Point) void {
        ui.pointer = pt;
        ui.rehover();
    }

    fn rehover(ui: *Ui) void {
        const now = if (ui.pointer) |pt| ui.hitTest(pt.x, pt.y) else null;
        if (now != ui.hot) {
            ui.hot = now;
            ui.needs = true;
        }
    }

    fn press(ui: *Ui, x: f32, y: f32) void {
        const hit = ui.hitTest(x, y) orelse return;
        const st = ui.shown(hit) orelse return;
        // A disabled widget takes the press (nothing behind it gets it) but does nothing.
        if (!st.enabled) return;
        ui.active = hit;
        ui.armed = null;
        if (st.focusable) ui.focus = hit;
        ui.focus_visible = false;
        ui.needs = true;
    }

    fn onKey(ui: *Ui, k: event_mod.KeyEvent) void {
        const plain = !k.mods.ctrl and !k.mods.alt and !k.mods.super;
        switch (k.key) {
            .tab => if (k.down and plain) {
                ui.moveFocus(!k.mods.shift);
                ui.armed = null;
                ui.focus_visible = true;
                ui.needs = true;
            },
            .enter => if (k.down and !k.repeat and plain) {
                if (ui.focusedEnabled()) |f| {
                    ui.addClick(f);
                    ui.focus_visible = true;
                    ui.needs = true;
                }
            },
            .space => if (k.down) {
                if (k.repeat or !plain) return;
                if (ui.focusedEnabled()) |f| {
                    ui.armed = f;
                    ui.focus_visible = true;
                    ui.needs = true;
                }
            } else if (ui.armed) |a| {
                if (ui.focusedEnabled() == a) ui.addClick(a);
                ui.armed = null;
                ui.needs = true;
            },
            .escape => if (k.down) {
                if (ui.armed != null) {
                    ui.armed = null;
                    ui.needs = true;
                } else if (ui.active != null) {
                    ui.active = null;
                    ui.needs = true;
                }
            },
            .other => {},
        }
    }

    /// The topmost widget at (x, y) in the frame on screen (left and top edges in).
    fn hitTest(ui: *const Ui, x: f32, y: f32) ?Id {
        var best: ?*const WidgetState = null;
        for (ui.states.items) |*st| {
            if (st.seen != ui.shown_frame or ui.shown_frame == 0) continue;
            if (!st.rect.contains(x, y)) continue;
            if (best == null or st.order > best.?.order) best = st;
        }
        return if (best) |b| b.id else null;
    }

    /// A widget's state if the frame on screen has it.
    fn shown(ui: *const Ui, id: Id) ?*const WidgetState {
        if (ui.shown_frame == 0) return null;
        for (ui.states.items) |*st| if (st.id == id and st.seen == ui.shown_frame) return st;
        return null;
    }

    fn focusedEnabled(ui: *const Ui) ?Id {
        const f = ui.focus orelse return null;
        const st = ui.shown(f) orelse return null;
        return if (st.enabled and st.focusable) f else null;
    }

    /// Moves focus to the next (or previous) focusable widget of the frame on screen, wrapping.
    fn moveFocus(ui: *Ui, forward: bool) void {
        const cur: ?u32 = if (ui.focus) |f| if (ui.shown(f)) |st| (if (st.focusable) st.order else null) else null else null;
        var best: ?*const WidgetState = null;
        var wrap: ?*const WidgetState = null;
        for (ui.states.items) |*st| {
            if (st.seen != ui.shown_frame or ui.shown_frame == 0 or !st.focusable) continue;
            if (forward) {
                if (wrap == null or st.order < wrap.?.order) wrap = st;
                if (cur) |c| if (st.order > c and (best == null or st.order < best.?.order)) {
                    best = st;
                };
            } else {
                if (wrap == null or st.order > wrap.?.order) wrap = st;
                if (cur) |c| if (st.order < c and (best == null or st.order > best.?.order)) {
                    best = st;
                };
            }
        }
        const to = best orelse wrap;
        ui.focus = if (to) |t| t.id else null;
    }

    fn addClick(ui: *Ui, id: Id) void {
        ui.needs = true;
        for (ui.clicks[0..ui.click_len]) |*c| if (c.id == id) {
            c.count +|= 1;
            return;
        };
        if (ui.click_len == max_pending) return;
        ui.clicks[ui.click_len] = .{ .id = id, .count = 1 };
        ui.click_len += 1;
    }

    /// Takes one waiting click of `id`, and asks for another frame: the app's state has
    /// probably changed, and widgets built before this one (a count above its button) show it
    /// only then. A second waiting click is taken in that frame.
    fn takeClick(ui: *Ui, id: Id) bool {
        for (ui.clicks[0..ui.click_len], 0..) |*c, i| if (c.id == id) {
            c.count -= 1;
            if (c.count == 0) {
                ui.click_len -= 1;
                ui.clicks[i] = ui.clicks[ui.click_len];
            }
            ui.needs = true;
            return true;
        };
        return false;
    }

    fn dropClicks(ui: *Ui, id: Id) void {
        for (ui.clicks[0..ui.click_len], 0..) |c, i| if (c.id == id) {
            ui.click_len -= 1;
            ui.clicks[i] = ui.clicks[ui.click_len];
            return;
        };
    }

    // ── frames ───────────────────────────────────────────────────────────────────────────────

    /// Starts a frame. Every widget call until `endFrame` adds to it.
    pub fn beginFrame(ui: *Ui, info: FrameInfo) void {
        ui.frame_no += 1;
        ui.building = true;
        ui.info = info;
        ui.needs = false;
        ui.err = null;
        ui.next_order = 0;
        ui.overflow = 0;
        ui.hint = 0;
        ui.list.reset();
        ui.faces = .{
            .body = ui.fonts.byWeight(ui.theme.body.weight),
            .heading = ui.fonts.byWeight(ui.theme.heading.weight),
            .button = ui.fonts.byWeight(ui.theme.button.weight),
        };
        ui.depth = 1;
        ui.stack[0] = .{
            .kind = .column,
            .scope = id_mod.root,
            .key = id_mod.root ^ 0x5041_494e_5400_0000,
            .avail = @floatFromInt(info.size[0]),
        };
    }

    /// Ends the frame: its commands, what changed, and whether a fade still runs. The frame's
    /// first error, if any, is returned instead, and the next frame is drawn whole.
    pub fn endFrame(ui: *Ui) Error!Output {
        if (!ui.building) return error.NoFrame;
        if (ui.depth != 1 or ui.overflow != 0) ui.fail(error.Unbalanced);
        ui.building = false;
        const now = ui.info.now;
        const frame = ui.frame_no;

        // Widgets that are gone: their clicks go, and a press, Space or focus on them ends.
        var animating = false;
        var i: usize = 0;
        while (i < ui.states.items.len) {
            const st = &ui.states.items[i];
            if (st.seen != frame) {
                ui.dropClicks(st.id);
                if (ui.active == st.id) ui.active = null;
                if (ui.armed == st.id) ui.armed = null;
                if (ui.focus == st.id) ui.focus = ui.nextFocusAfter(st.order, frame);
                if (st.seen + keep_frames < frame) {
                    _ = ui.states.swapRemove(i);
                    continue;
                }
            } else if (st.feel.moving(now)) animating = true;
            i += 1;
        }
        ui.shown_frame = frame;
        ui.animating = animating;
        // The layout may have moved a widget under a still pointer: one more frame shows the
        // new hover (research 2026-12-09 §2).
        ui.rehover();

        const buffer = ui.info.scale.bufferSize(ui.info.size[0], ui.info.size[1]);
        const region = ui.damage.compute(&ui.list, ui.info.scale, buffer[0], buffer[1]) catch |e| blk: {
            ui.fail(e);
            break :blk draw.Region{};
        };
        if (ui.err) |e| {
            ui.damage.invalidate();
            ui.needs = true;
            return e;
        }
        return .{ .list = &ui.list, .damage = region, .animating = animating };
    }

    /// Where focus goes when its widget disappears: the first focusable widget built after the
    /// place it had, else the last one before it, else nowhere.
    fn nextFocusAfter(ui: *const Ui, order: u32, frame: u64) ?Id {
        var after: ?*const WidgetState = null;
        var before: ?*const WidgetState = null;
        for (ui.states.items) |*st| {
            if (st.seen != frame or !st.focusable) continue;
            if (st.order >= order) {
                if (after == null or st.order < after.?.order) after = st;
            } else if (before == null or st.order > before.?.order) before = st;
        }
        const to = after orelse before orelse return null;
        return to.id;
    }

    /// Keeps the frame's first error.
    pub fn fail(ui: *Ui, e: Error) void {
        if (ui.err == null) ui.err = e;
    }

    // ── layout ───────────────────────────────────────────────────────────────────────────────

    /// Opens a column: children go one under the other. Close it with `end`.
    pub fn column(ui: *Ui, style: Container) void {
        ui.open(.column, style);
    }

    /// Opens a row: children go one after the other, left to right. Close it with `end`.
    pub fn row(ui: *Ui, style: Container) void {
        ui.open(.row, style);
    }

    /// Opens an id scope: widgets inside get ids from `key` and their labels, so the same label
    /// can repeat across scopes (a "Remove" button on every row of a list). `key` is a string
    /// or a plain value (an integer row id). Close it with `end`.
    pub fn scope(ui: *Ui, key: anytype) void {
        if (!ui.push()) return;
        const parent = ui.stack[ui.depth - 2];
        ui.stack[ui.depth - 1] = .{ .kind = .scope, .scope = id_mod.ofValue(parent.scope, key), .key = parent.key };
    }

    /// Closes the last `column`, `row` or `scope`.
    pub fn end(ui: *Ui) void {
        if (ui.overflow > 0) {
            ui.overflow -= 1;
            return;
        }
        if (ui.depth <= 1) return ui.fail(error.Unbalanced);
        const done = ui.stack[ui.depth - 1];
        ui.depth -= 1;
        if (done.kind == .scope) return;
        const parent = ui.container();
        const pad = done.style.pad;
        // A column fills its parent column's width (so its own children can centre in it); in
        // a row it is as wide as its widest child.
        const outer: [2]f32 = switch (done.kind) {
            .column => .{ (if (parent.kind == .row) done.cross else done.avail) + 2 * pad, done.main + 2 * pad },
            else => .{ done.main + 2 * pad, done.cross + 2 * pad },
        };
        _ = ui.advance(parent, outer[0], outer[1], false);
    }

    fn open(ui: *Ui, kind: @FieldType(Open, "kind"), style: Container) void {
        const parent = ui.container();
        const at = ui.peek(parent);
        const index = parent.count;
        if (!ui.push()) return;
        const pad = @max(style.pad, 0);
        ui.stack[ui.depth - 1] = .{
            .kind = kind,
            .scope = ui.stack[ui.depth - 2].scope,
            .key = std.hash.Wyhash.hash(parent.key, std.mem.asBytes(&index)),
            .x = at[0] + pad,
            .y = at[1] + pad,
            .avail = @max(at[2] - 2 * pad, 0),
            .style = .{ .pad = pad, .gap = @max(style.gap, 0), .@"align" = style.@"align" },
        };
    }

    fn push(ui: *Ui) bool {
        if (ui.depth == max_depth) {
            ui.overflow += 1;
            ui.fail(error.TooDeep);
            return false;
        }
        ui.depth += 1;
        return true;
    }

    /// The innermost column or row.
    fn container(ui: *Ui) *Open {
        var d = ui.depth;
        while (d > 1 and ui.stack[d - 1].kind == .scope) d -= 1;
        return &ui.stack[d - 1];
    }

    /// Where the next child of `c` starts, and the width it may take.
    fn peek(ui: *Ui, c: *const Open) [3]f32 {
        _ = ui;
        const gap: f32 = if (c.count > 0) c.style.gap else 0;
        return switch (c.kind) {
            .row => .{ c.x + c.main + gap, c.y, @max(c.avail - c.main - gap, 0) },
            else => .{ c.x, c.y + c.main + gap, c.avail },
        };
    }

    /// Places a child of `w` × `h` in `c` and returns its rectangle.
    fn advance(ui: *Ui, c: *Open, w: f32, h: f32, aligned: bool) draw.Rect {
        const at = ui.peek(c);
        const gap: f32 = if (c.count > 0) c.style.gap else 0;
        var x = at[0];
        if (aligned and c.kind == .column) switch (c.style.@"align") {
            .start => {},
            .center => x += @max(c.avail - w, 0) / 2,
            .end => x += @max(c.avail - w, 0),
        };
        c.count += 1;
        switch (c.kind) {
            .row => {
                c.main += gap + w;
                c.cross = @max(c.cross, h);
            },
            else => {
                c.main += gap + h;
                c.cross = @max(c.cross, w);
            },
        }
        return .{ .x = x, .y = at[1], .w = w, .h = h };
    }

    /// The width a new child of the innermost container may take.
    pub fn available(ui: *Ui) f32 {
        const c = ui.container();
        return ui.peek(c)[2];
    }

    /// Reserves a `w` × `h` rectangle for the next child (aligned as its column says). For
    /// widgets built outside zui.
    pub fn place(ui: *Ui, w: f32, h: f32) draw.Rect {
        return ui.advance(ui.container(), @max(w, 0), @max(h, 0), true);
    }

    /// The paint key for the next child without an id: its parent's key and its place.
    pub fn placeKey(ui: *Ui) u64 {
        const c = ui.container();
        return std.hash.Wyhash.hash(c.key ^ 0x7465_7874, std.mem.asBytes(&c.count));
    }

    /// The id scope widgets are in now.
    pub fn scopeId(ui: *const Ui) Id {
        return ui.stack[ui.depth - 1].scope;
    }

    // ── widgets ──────────────────────────────────────────────────────────────────────────────

    /// A heading: one line in the theme's heading style.
    pub fn heading(ui: *Ui, words: []const u8) void {
        ui.line(ui.theme.heading, ui.faces.heading, ui.theme.text, words);
    }

    /// A line of text, formatted (`std.fmt`): `ui.label("{d} clicks", .{s.count})`. Formatted
    /// text past 256 bytes is cut; a line too wide for its container ends in "…".
    pub fn label(ui: *Ui, comptime fmt: []const u8, args: anytype) void {
        var buf: [256]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buf);
        w.print(fmt, args) catch {};
        ui.line(ui.theme.body, ui.faces.body, ui.theme.text, utf8Prefix(w.buffered()));
    }

    /// A button with a text label. Returns true once for each click (or Enter, or Space released
    /// on it): `if (ui.button("Add one", .{ .kind = .primary })) s.count += 1;`.
    pub fn button(ui: *Ui, words: []const u8, options: button_mod.Options) bool {
        return button_mod.button(ui, words, options);
    }

    fn line(ui: *Ui, style: theme_mod.TextStyle, face: text.FaceId, color: draw.Color, words: []const u8) void {
        const ts: text.Style = .{ .face = face, .size = style.size };
        const most = ui.available();
        const w = @min(text.measure(ui.fonts, ts, words), most);
        const place_key = ui.placeKey();
        const r = ui.place(w, ui.fonts.get(face).lineHeight(style.size));
        ui.list.element(place_key) catch return ui.fail(error.OutOfMemory);
        _ = text.addText(&ui.list, ui.fonts, ts, r.x, r.y, color, words, most) catch return ui.fail(error.OutOfMemory);
    }

    /// The state of the stateful widget `id` for this frame, made if new. Null when it can't be
    /// had (out of memory, or a duplicate id): the widget is then drawn without state.
    pub fn claim(ui: *Ui, id: Id, role: Role, visible_label: []const u8) ?*WidgetState {
        const items = ui.states.items;
        var found: ?usize = null;
        if (ui.hint < items.len and items[ui.hint].id == id) {
            found = ui.hint;
        } else for (items, 0..) |st, i| if (st.id == id) {
            found = i;
            break;
        };
        const index = found orelse blk: {
            ui.states.append(ui.gpa, .{ .id = id, .role = role, .label_hash = 0 }) catch {
                ui.fail(error.OutOfMemory);
                return null;
            };
            break :blk ui.states.items.len - 1;
        };
        const st = &ui.states.items[index];
        if (st.seen == ui.frame_no) {
            const n = @min(visible_label.len, ui.duplicate_buf.len);
            @memcpy(ui.duplicate_buf[0..n], visible_label[0..n]);
            ui.duplicate_len = n;
            if (std.debug.runtime_safety) ui.fail(error.DuplicateId);
            return null;
        }
        // A widget not built last frame starts afresh: no fade from an old life.
        if (st.seen + 1 != ui.frame_no) st.feel = .{};
        st.role = role;
        st.label_hash = std.hash.Wyhash.hash(0, visible_label);
        st.seen = ui.frame_no;
        st.order = ui.next_order;
        ui.next_order += 1;
        ui.hint = index + 1;
        return st;
    }

    /// What the pointer and Space hold now: `ui.holds().on(id, enabled)` is what they do to the
    /// widget `id`.
    pub fn holds(ui: *const Ui) feel_mod.Holds {
        return .{ .hot = ui.hot, .active = ui.active, .armed = ui.armed };
    }

    /// Takes a waiting click of `id` (for widgets built outside zui).
    pub fn clicked(ui: *Ui, id: Id) bool {
        return ui.takeClick(id);
    }

    // ── queries ──────────────────────────────────────────────────────────────────────────────

    /// The one widget of `role` labelled `visible_label` in the frame on screen; null when there
    /// is none, or more than one.
    pub fn find(ui: *const Ui, role: Role, visible_label: []const u8) ?Node {
        const h = std.hash.Wyhash.hash(0, visible_label);
        var hit: ?*const WidgetState = null;
        for (ui.states.items) |*st| {
            if (st.seen != ui.shown_frame or ui.shown_frame == 0 or st.role != role or st.label_hash != h) continue;
            if (hit != null) return null;
            hit = st;
        }
        const st = hit orelse return null;
        return ui.node(st);
    }

    /// The widget with keyboard focus, as the frame on screen shows it.
    pub fn focused(ui: *const Ui) ?Node {
        const f = ui.focus orelse return null;
        return ui.node(ui.shown(f) orelse return null);
    }

    fn node(ui: *const Ui, st: *const WidgetState) Node {
        const r = ui.holds().on(st.id, st.enabled);
        return .{
            .id = st.id,
            .role = st.role,
            .rect = st.rect,
            .enabled = st.enabled,
            .focused = ui.focus == st.id,
            .hovered = r.hovered,
            .pressed = r.held,
        };
    }
};

/// The longest prefix of `bytes` that doesn't end inside a UTF-8 character.
fn utf8Prefix(bytes: []const u8) []const u8 {
    var end = bytes.len;
    var back: usize = 0;
    while (end > 0 and back < 4) : (back += 1) {
        const b = bytes[end - 1];
        if (b & 0x80 == 0) return bytes[0..end]; // ASCII: complete
        if (b & 0xc0 == 0xc0) {
            // A lead byte: complete only if all its continuation bytes are there.
            const need: usize = if (b & 0xe0 == 0xc0) 2 else if (b & 0xf0 == 0xe0) 3 else 4;
            return if (bytes.len - (end - 1) >= need) bytes else bytes[0 .. end - 1];
        }
        end -= 1;
    }
    return bytes[0..end];
}

test "a formatted label cut at its buffer stays whole UTF-8" {
    try std.testing.expectEqualStrings("ab", utf8Prefix("ab"));
    try std.testing.expectEqualStrings("a", utf8Prefix("a\xc3"));
    try std.testing.expectEqualStrings("a\xc3\xa9", utf8Prefix("a\xc3\xa9"));
    try std.testing.expectEqualStrings("a", utf8Prefix("a\xe2\x80"));
    try std.testing.expectEqualStrings("", utf8Prefix(""));
}
