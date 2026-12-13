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
//! that button. Clicks that came before one frame are handed out in their order, one a build.
//! `input` says whether a frame is needed: a pointer moving over nothing changes nothing, so an
//! idle window stays asleep.
//!
//! **Focus** is an id. Tab and Shift+Tab move it in build order, wrapping; Enter activates the
//! focused button on key down, Space presses it and activates on release (repeats never
//! activate). A click focuses a button without showing the ring; the ring shows once the
//! keyboard is used, and hides while the window doesn't have keyboard focus.
//!
//! **Typing** goes to the text target with focus (`textTarget`) in the frame on screen: text as
//! the platform commits it (`inputText`), and editing keys (Backspace, arrows, Enter). Each comes
//! out of `typed` once, in the order it came, and in order with clicks.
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
//! **Motion** belongs to the app (`motion.Track`s in its state); `animate`, `follow` and `progress`
//! show it in a frame and gather what it needs next into one answer. An event given with its time
//! (`inputAt`) counts from then, not from the frame that shows it.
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
const drag_mod = @import("drag.zig");
const typing_mod = @import("typing.zig");
const motion_mod = @import("motion");

const Id = id_mod.Id;
const Theme = theme_mod.Theme;
const Event = event_mod.Event;
const Next = motion_mod.Next;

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
    /// `animate` got a target that isn't a finite number, or a track whose spring or tolerance
    /// can't be used. The track is left as it was. Only safe builds report it; others go on with
    /// the old target.
    BadMotion,
};

/// How deep containers and scopes nest.
pub const max_depth = 32;
/// How many clicks can wait at once. They are handed out in the order they came, one a build.
pub const max_pending = 32;
/// Frames a widget's state is kept after it was last built.
pub const keep_frames = 3;

/// What a stateful widget is, for queries (tests now, a screen reader later).
pub const Role = enum {
    /// A push button.
    button,
    /// Something that can be dragged (`Ui.handle`).
    handle,
    /// Something typed into (`Ui.textTarget`).
    text,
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
    /// Something is still moving or fading: build another frame when the display is ready for one
    /// (`Surface.animate(true)`), until this is false.
    animating: bool,
    /// When the next frame is due without any input: at the next one the display is ready for, at a
    /// time (`Loop.wakeAt`), or never.
    next: Next,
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

/// A click waiting to be taken, and when it happened (null: nobody said).
const Click = struct { id: Id, at: ?u64, serial: u64 };
const Taken = enum { none, click, drag, typing };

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
    /// Things move and fade. False is reduced motion: `animate`, `follow` and `progress` show
    /// where they would end, and a button's states show at once. Change it with `setMotion`.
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
    /// The drag of a handle, and what of it waits to be taken.
    drags: drag_mod.Drags = .{},
    /// What was typed into text targets and waits to be taken.
    typing: typing_mod.Queue = .{},
    /// When the event happened that this build (or the one it follows up) took.
    cause: ?u64 = null,
    /// Give each click its own build. Consecutive drag updates can be taken together.
    took: Taken = .none,
    /// A frame is needed: input changed something, or a follow-up is due.
    needs: bool = true,
    /// The last frame left something moving or fading.
    animating: bool = false,
    /// The last frame left a button fading.
    fading: bool = false,
    /// What the views of this frame asked for with `request`; then, what the last one did.
    asked: Next = .rest,
    /// When a frame is due though nothing moves until then, or null.
    wake: ?u64 = null,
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
    /// due, or something moves or fades (build that one when the display is ready for a frame).
    pub fn needsFrame(ui: *const Ui) bool {
        return ui.needs or ui.animating;
    }

    /// `needsFrame`, or a time something waits for has come (`deadline`).
    pub fn needsFrameAt(ui: *const Ui, now: u64) bool {
        return ui.needsFrame() or (if (ui.wake) |t| now >= t else false);
    }

    /// Maximum builds for one presentation. Read once before the first build, then stop as
    /// soon as `needs` is false. Allow one build per queued event, one to show its effect
    /// above the widget and one to update hover after layout moves. The queues are bounded,
    /// so a view that invalidates itself every build cannot keep the runner here forever.
    pub fn buildLimit(ui: *const Ui) usize {
        return @max(3, ui.click_len + ui.drags.len + ui.typing.len + 2);
    }

    /// When to wake with nothing else going on, or null: give it to `Loop.wakeAt`. Once it has
    /// passed but the display isn't ready for a frame, don't: the display's own message wakes the
    /// loop, and a deadline in the past would keep it spinning.
    pub fn deadline(ui: *const Ui) ?u64 {
        return ui.wake;
    }

    /// Turns motion on, or off for reduced motion. What moves now ends at once in the next frame.
    pub fn setMotion(ui: *Ui, on: bool) void {
        if (ui.motion == on) return;
        ui.motion = on;
        ui.needs = true;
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

    /// Takes one input event that nobody timed: what it starts, starts with the next frame. Returns
    /// whether it changed anything a frame would show (also kept in `needsFrame`).
    pub fn input(ui: *Ui, ev: Event) bool {
        return ui.take(ev, null);
    }

    /// Takes one input event that happened at `at` (monotonic ns, the frames' clock, not later than
    /// the next frame's `now`). What it starts, starts then, so a late or missed frame changes
    /// nothing but itself. A drag needs this to know its speed.
    pub fn inputAt(ui: *Ui, ev: Event, at: u64) bool {
        return ui.take(ev, at);
    }

    fn take(ui: *Ui, ev: Event, at: ?u64) bool {
        const before = ui.needs;
        const before_holds = ui.holds();
        ui.needs = false;
        switch (ev) {
            .pointer_move => |pt| {
                ui.movePointer(pt);
                if (ui.drags.move(pt.x, pt.y, at)) ui.needs = true;
            },
            .pointer_press => |pr| {
                ui.movePointer(.{ .x = pr.x, .y = pr.y });
                if (pr.button == .left) ui.press(pr.x, pr.y, at);
            },
            .pointer_release => |pr| {
                if (pr.button == .left) if (ui.active) |a| {
                    // A text target is pressed to focus it, not clicked.
                    if (!ui.drags.release(pr.x, pr.y, at) and ui.hitTest(pr.x, pr.y) == a and !ui.isText(a)) ui.addClick(a, at);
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
                    ui.drags.cancel(at);
                    ui.active = null;
                    ui.needs = true;
                }
                ui.rehover();
            },
            .key => |k| ui.onKey(k, at),
            .window_focus => |in| {
                if (ui.window_focused != in) ui.needs = true;
                ui.window_focused = in;
                if (!in and ui.armed != null) {
                    ui.armed = null;
                    ui.needs = true;
                }
            },
        }
        if (at) |t| ui.react(before_holds, t);
        const changed = ui.needs;
        ui.needs = before or changed;
        return changed;
    }

    /// Starts the fades of the widgets an event at `at` touched, at `at`. Without this they start
    /// with the next frame (`button` sees to that), which is all an untimed event can have.
    fn react(ui: *Ui, before: feel_mod.Holds, at: u64) void {
        const after = ui.holds();
        if (std.meta.eql(before, after)) return;
        const timing: feel_mod.Timing = .of(ui.theme, ui.motion);
        for ([_]?Id{ before.hot, before.active, before.armed, after.hot, after.active, after.armed }) |touched| {
            const id = touched orelse continue;
            for (ui.states.items) |*st| if (st.id == id and st.seen == ui.shown_frame and st.enabled and st.role == .button) {
                st.feel.update(after.on(id, true), timing, at);
            };
        }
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

    fn press(ui: *Ui, x: f32, y: f32, at: ?u64) void {
        const hit = ui.hitTest(x, y) orelse return;
        const st = ui.shown(hit) orelse return;
        // A disabled widget takes the press (nothing behind it gets it) but does nothing.
        if (!st.enabled) return;
        ui.active = hit;
        ui.armed = null;
        if (st.role == .handle) ui.drags.grab(hit, x, y, at);
        if (st.focusable) ui.focus = hit;
        ui.focus_visible = false;
        ui.needs = true;
    }

    fn onKey(ui: *Ui, k: event_mod.KeyEvent, at: ?u64) void {
        const plain = !k.mods.ctrl and !k.mods.alt and !k.mods.super;
        // A text target with focus takes its editing keys, and Space is its text, not a press.
        if (ui.focusedText()) |t| switch (k.key) {
            .enter, .escape, .backspace, .delete, .left, .right, .up, .down, .home, .end => {
                if (k.down and ui.typing.addKey(t, k, ui.drags.last_click, at)) ui.needs = true;
                // Escape still lets go of a press.
                if (k.key != .escape) return;
            },
            .space => return,
            .tab, .other => {},
        };
        switch (k.key) {
            .tab => if (k.down and plain) {
                ui.moveFocus(!k.mods.shift);
                ui.armed = null;
                ui.focus_visible = true;
                ui.needs = true;
            },
            .enter => if (k.down and !k.repeat and plain) {
                if (ui.focusedEnabled()) |f| {
                    ui.addClick(f, at);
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
                if (ui.focusedEnabled() == a) ui.addClick(a, at);
                ui.armed = null;
                ui.needs = true;
            },
            .escape => if (k.down) {
                if (ui.armed != null) {
                    ui.armed = null;
                    ui.needs = true;
                } else if (ui.active != null) {
                    ui.drags.cancel(at);
                    ui.active = null;
                    ui.needs = true;
                }
            },
            .backspace, .delete, .left, .right, .up, .down, .home, .end, .other => {},
        }
    }

    /// Takes text the person typed, at `at` (monotonic ns, as `inputAt`) or untimed: `zui.run`
    /// passes on the seat's commits (`input.Seat.takeCommit`). It goes to the text target with
    /// focus in the frame on screen, to come out of `typed`. Returns whether it was taken: false
    /// with no text target focused, for text that isn't UTF-8 or holds a control character, and
    /// when `typing.Queue` is full (more than a frame's worth of typing waits).
    pub fn inputText(ui: *Ui, bytes: []const u8, at: ?u64) bool {
        const t = ui.focusedText() orelse return false;
        if (!insertable(bytes)) return false;
        if (!ui.typing.addText(t, bytes, ui.drags.last_click, at)) return false;
        ui.needs = true;
        return true;
    }

    /// The text target with focus in the frame on screen.
    fn focusedText(ui: *const Ui) ?Id {
        const f = ui.focusedEnabled() orelse return null;
        return if (ui.isText(f)) f else null;
    }

    fn isText(ui: *const Ui, id: Id) bool {
        const st = ui.shown(id) orelse return false;
        return st.role == .text;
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

    fn addClick(ui: *Ui, id: Id, at: ?u64) void {
        ui.needs = true;
        if (ui.click_len == max_pending) return;
        ui.drags.last_click += 1;
        ui.clicks[ui.click_len] = .{ .id = id, .at = at, .serial = ui.drags.last_click };
        ui.click_len += 1;
    }

    // Merge the two bounded queues by arrival order. Timestamps may be equal or absent.
    fn dragFirst(ui: *const Ui) bool {
        return ui.drags.waiting() and (ui.click_len == 0 or ui.drags.queue[0].after_click < ui.clicks[0].serial);
    }

    // Typing and clicks are ordered the same way; typing and drags need no order between them.
    fn typingFirst(ui: *const Ui) bool {
        return ui.typing.waiting() and (ui.click_len == 0 or ui.typing.firstAfterClick() < ui.clicks[0].serial);
    }

    /// Takes the click of `id` if it is the one that has waited longest, and asks for another
    /// frame: the app's state has probably changed, and widgets built before this one (a count
    /// above its button) show it only then. The next click waiting, this widget's or another's, is
    /// taken in that frame, so the app sees clicks in the order they were made.
    fn takeClick(ui: *Ui, id: Id) bool {
        if (ui.click_len == 0 or ui.clicks[0].id != id or ui.took != .none or ui.dragFirst() or ui.typingFirst()) return false;
        ui.caused(.click, ui.clicks[0].at);
        ui.click_len -= 1;
        std.mem.copyForwards(Click, ui.clicks[0..ui.click_len], ui.clicks[1..][0..ui.click_len]);
        return true;
    }

    /// This build took an event that happened at `at`: what the app changes now, it changes because
    /// of it, in this build or (above the widget) in the next.
    fn caused(ui: *Ui, kind: Taken, at: ?u64) void {
        ui.cause = at;
        ui.took = kind;
        ui.needs = true;
    }

    fn dropClicks(ui: *Ui, id: Id) void {
        var kept: usize = 0;
        for (ui.clicks[0..ui.click_len]) |c| if (c.id != id) {
            ui.clicks[kept] = c;
            kept += 1;
        };
        ui.click_len = kept;
    }

    // ── frames ───────────────────────────────────────────────────────────────────────────────

    /// Starts a frame. Every widget call until `endFrame` adds to it.
    pub fn beginFrame(ui: *Ui, info: FrameInfo) void {
        ui.frame_no += 1;
        ui.building = true;
        ui.info = info;
        ui.needs = false;
        // The build after one that took an event shows what that event changed.
        if (ui.took == .none) ui.cause = null;
        ui.took = .none;
        ui.typing.compact();
        ui.asked = .rest;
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

        // If nobody asked for the oldest event, don't let it block the queue. Do this
        // before removing vanished widgets so we don't discard the next widget's event.
        if (ui.took == .none) {
            if (ui.dragFirst()) {
                ui.drags.drop(ui.drags.queue[0].id);
            } else if (ui.typingFirst()) {
                ui.typing.drop(ui.typing.first().?);
            } else if (ui.click_len > 0) ui.dropClicks(ui.clicks[0].id);
        }

        // Widgets that are gone: their clicks go, and a press, Space or focus on them ends.
        var fading = false;
        var i: usize = 0;
        while (i < ui.states.items.len) {
            const st = &ui.states.items[i];
            if (st.seen != frame) {
                ui.dropClicks(st.id);
                ui.drags.drop(st.id);
                ui.typing.drop(st.id);
                if (ui.active == st.id) ui.active = null;
                if (ui.armed == st.id) ui.armed = null;
                if (ui.focus == st.id) ui.focus = ui.nextFocusAfter(st.order, frame);
                if (st.seen + keep_frames < frame) {
                    _ = ui.states.swapRemove(i);
                    continue;
                }
            } else if (st.feel.moving(now)) fading = true;
            i += 1;
        }
        ui.shown_frame = frame;
        const next: Next = if (fading) .frame else ui.asked;
        ui.animating = next == .frame;
        ui.fading = fading;
        ui.wake = next.deadline();
        if (ui.click_len > 0 or ui.drags.waiting() or ui.typing.waiting()) ui.needs = true;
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
        return .{ .list = &ui.list, .damage = region, .animating = ui.animating, .next = next };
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

    // ── motion ───────────────────────────────────────────────────────────────────────────────

    /// This frame's time, monotonic ns: the one reading everything in it is drawn for.
    pub fn time(ui: *const Ui) u64 {
        return ui.info.now;
    }

    /// When what this build changes happened: the time of the click or drag it took (or that the
    /// build it follows up took), or this frame's time when there was none or nobody timed it. Give
    /// it to a track's edits or keep it as a timeline's start, so the frame rate doesn't matter.
    pub fn eventTime(ui: *const Ui) u64 {
        return @min(ui.cause orelse ui.info.now, ui.info.now);
    }

    /// Where `track` is in this frame on its way to `target`, asking for frames until it is there. A
    /// new target turns it round at `eventTime`, keeping its place and speed. The app owns the
    /// track; not calling this (the thing isn't shown) asks for nothing. With reduced motion it is
    /// at `target` at once.
    pub fn animate(ui: *Ui, track: *motion_mod.Track, target: f32) f32 {
        if (ui.motion) track.to(target, ui.eventTime()) catch ui.badMotion() else track.jump(target) catch ui.badMotion();
        return ui.follow(track).value;
    }

    /// Where a track that was set going elsewhere (a fling, a drag) is in this frame, asking for
    /// frames until it rests. With reduced motion it is where it would end.
    pub fn follow(ui: *Ui, track: *motion_mod.Track) motion_mod.Sample {
        if (!ui.motion) track.finish();
        const s = track.sample(ui.info.now);
        ui.request(s.next);
        return s;
    }

    /// `follow` for a fling between two ends (a list, a knob on a rail): past `min` or `max` it springs
    /// back from the moment and speed it passed it. With reduced motion it rests inside them.
    pub fn followWithin(ui: *Ui, track: *motion_mod.Track, min: f32, max: f32) motion_mod.Sample {
        _ = track.keepWithin(min, max, if (ui.motion) ui.info.now else std.math.maxInt(u64)) catch ui.badMotion();
        return ui.follow(track);
    }

    /// How far `part` of a timeline that started at `origin` has got in this frame, 0 to 1, asking
    /// for a frame while it moves and for its start while it waits. With reduced motion, 1.
    pub fn progress(ui: *Ui, part: motion_mod.Part, origin: u64) f32 {
        if (!ui.motion) return 1;
        return ui.show(part.sample(origin, ui.info.now));
    }

    /// The value of any sample taken at `time`, asking for what it needs next. The way in for
    /// keyframes, clocks and an app's own motion. It doesn't look at `motion`: for reduced motion,
    /// sample the end.
    pub fn show(ui: *Ui, s: motion_mod.Sample) f32 {
        ui.request(s.next);
        return s.value;
    }

    /// Asks for the next frame, or for one at a time. Everything asked for in a frame becomes one
    /// need, `Output.next`; it holds for this frame only, so something no longer drawn keeps
    /// nothing awake.
    pub fn request(ui: *Ui, next: Next) void {
        ui.asked = ui.asked.sooner(next);
    }

    fn badMotion(ui: *Ui) void {
        if (std.debug.runtime_safety) ui.fail(error.BadMotion);
    }

    /// Makes `rect` something that can be dragged, known by `key` in the current scope: a press on
    /// it starts a drag that goes on wherever the pointer goes until the release. It draws nothing
    /// and takes no place in the layout (`place` does). Later ones are on top. Take what happened to
    /// it with `dragged`.
    pub fn handle(ui: *Ui, key: []const u8, rect: draw.Rect) drag_mod.Handle {
        const id = id_mod.of(ui.scopeId(), key);
        if (ui.claim(id, .handle, key)) |st| {
            st.rect = rect;
            st.enabled = true;
            st.focusable = false;
        }
        const r = ui.holds().on(id, true);
        return .{ .id = id, .held = ui.active == id, .hovered = r.hovered };
    }

    /// The next thing that happened to the drag of `h`, oldest first, or null: grabbed, moved, let
    /// go, cancelled. Call it in a loop. `eventTime` is its time until the next one is taken.
    ///
    /// ```zig
    /// while (ui.dragged(knob)) |d| switch (d.phase) { ... }
    /// ```
    pub fn dragged(ui: *Ui, h: drag_mod.Handle) ?drag_mod.Drag {
        if (ui.took == .click or !ui.dragFirst()) return null;
        const d = ui.drags.next(h.id) orelse return null;
        ui.caused(.drag, if (d.timed) d.at else null);
        return d;
    }

    /// Makes `rect` something typed into, known by `key` in the current scope: a press on it or Tab
    /// gives it focus, and then typing goes to it. It draws nothing and takes no place in the layout
    /// (`place` does); the app draws the text and, while `focused`, a caret. Take what was typed
    /// with `typed`.
    pub fn textTarget(ui: *Ui, key: []const u8, rect: draw.Rect) typing_mod.Target {
        const id = id_mod.of(ui.scopeId(), key);
        if (ui.claim(id, .text, key)) |st| {
            st.rect = rect;
            st.enabled = true;
            st.focusable = true;
        }
        const focused_now = ui.focus == id;
        return .{
            .id = id,
            .focused = focused_now,
            .ring = focused_now and ui.focus_visible and ui.window_focused,
            .hovered = ui.holds().on(id, true).hovered,
        };
    }

    /// The next thing typed into `t`, oldest first, or null: text to insert, or an editing key.
    /// Call it in a loop; everything waiting comes out in one build. `eventTime` is its time until
    /// the next one is taken.
    ///
    /// ```zig
    /// while (ui.typed(field)) |t| switch (t) {
    ///     .text => |s| insert(s),
    ///     .key => |k| edit(k),
    /// };
    /// ```
    pub fn typed(ui: *Ui, t: typing_mod.Target) ?typing_mod.Typed {
        if (ui.took == .click or !ui.typingFirst()) return null;
        const got = ui.typing.next(t.id) orelse return null;
        ui.caused(.typing, got.at);
        return got.typed;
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
    /// text is limited to 256 bytes, keeping whole grapheme clusters. A line too wide for its
    /// container ends in "…".
    pub fn label(ui: *Ui, comptime fmt: []const u8, args: anytype) void {
        const limit = 256;
        var buf: [limit + 4]u8 = undefined; // Look ahead one code point at the byte limit.
        var w: std.Io.Writer = .fixed(&buf);
        w.print(fmt, args) catch {};
        const words = text.graphemePrefix(utf8Prefix(w.buffered()), limit);
        ui.line(ui.theme.body, ui.faces.body, ui.theme.text, words);
    }

    /// A button with a text label. Returns true once for each click (or Enter, or Space released
    /// on it): `if (ui.button("Add one", .{ .kind = .primary })) s.count += 1;`.
    pub fn button(ui: *Ui, words: []const u8, options: button_mod.Options) bool {
        return button_mod.button(ui, words, options);
    }

    fn line(ui: *Ui, style: theme_mod.TextStyle, face: text.FaceId, color: draw.Color, words: []const u8) void {
        const ts: text.Style = .{ .face = face, .size = style.size };
        const most = ui.available();
        // Measured once: the same width places the line and, where it fits, draws it.
        const full = text.measure(ui.fonts, ts, words);
        const w = @min(full, most);
        const place_key = ui.placeKey();
        const r = ui.place(w, ui.fonts.get(face).lineHeight(style.size));
        ui.list.element(place_key) catch return ui.fail(error.OutOfMemory);
        _ = text.render.addMeasured(&ui.list, ui.fonts, ts, r.x, r.y, color, words, full, most) catch return ui.fail(error.OutOfMemory);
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

    /// The widget the pointer holds pressed, as the frame on screen shows it.
    pub fn held(ui: *const Ui) ?Node {
        const a = ui.active orelse return null;
        return ui.node(ui.shown(a) orelse return null);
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

/// Text a text target can insert: UTF-8 with no C0 or C1 control character and no DEL.
fn insertable(bytes: []const u8) bool {
    const view = std.unicode.Utf8View.init(bytes) catch return false;
    var it = view.iterator();
    while (it.nextCodepoint()) |c| if (c < 0x20 or (c >= 0x7f and c <= 0x9f)) return false;
    return true;
}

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

test "a formatted label keeps a whole cluster at the byte limit" {
    const harness = @import("testing.zig");
    const View = struct {
        fn view(ui: *Ui, words: []const u8) void {
            ui.label("{s}", .{words});
        }
    };
    var h: harness.Harness = undefined;
    try h.init(std.testing.allocator, .{ .size = .{ 1800, 40 } });
    defer h.deinit();
    const prefix: [255]u8 = @splat('i');
    const short = prefix[0..252];
    for ([_][2][]const u8{
        .{ prefix ++ "e", prefix ++ "e" },
        .{ prefix ++ "ex", prefix ++ "e" },
        .{ prefix ++ "e\u{301}xyz", &prefix },
        .{ prefix ++ "1\u{fe0f}\u{20e3}", &prefix },
        .{ short ++ "👋🏽!", short },
    }) |pair| {
        const out = try h.frame(View.view, pair[0]);
        try std.testing.expectEqual(@as(usize, 1), out.list.commands.items.len);
        try std.testing.expectEqualStrings(pair[1], out.list.textOf(&out.list.commands.items[0].text));
    }
}

test "a line measured once is placed, cut, drawn and damaged as one measured, then fitted" {
    const harness = @import("testing.zig");
    const fonts_mod = @import("fonts.zig");
    const Lines = struct {
        once: bool,
        n: usize,

        /// `line` in as many words: measured to place it, then fitted from the start to draw it.
        fn twice(ui: *Ui, style: theme_mod.TextStyle, words: []const u8) void {
            const ts: text.Style = .{ .face = ui.faces.body, .size = style.size };
            const most = ui.available();
            const key = ui.placeKey();
            const r = ui.place(@min(text.measure(ui.fonts, ts, words), most), ui.fonts.get(ts.face).lineHeight(ts.size));
            ui.list.element(key) catch return ui.fail(error.OutOfMemory);
            _ = text.addText(&ui.list, ui.fonts, ts, r.x, r.y, ui.theme.text, words, most) catch return ui.fail(error.OutOfMemory);
        }

        fn view(ui: *Ui, s: @This()) void {
            for ([_]Align{ .start, .center, .end }) |how| {
                ui.column(.{ .pad = 5, .gap = 3, .@"align" = how });
                defer ui.end();
                ui.row(.{ .gap = 4 });
                for ([_]usize{ 0, s.n }) |n| {
                    var buf: [64]u8 = undefined;
                    const words = std.fmt.bufPrint(&buf, "AV To {d} “Wävy”", .{n}) catch unreachable;
                    if (s.once) ui.label("{s}", .{words}) else twice(ui, ui.theme.body, words);
                }
                ui.end();
                for ([_][]const u8{ "", "Notification settings", "Focus follows the mouse pointer" }) |words|
                    if (s.once) ui.heading(words) else twice(ui, ui.theme.heading, words);
            }
        }
    };
    var cut: usize = 0;
    var shown_whole: usize = 0;
    for ([_]u32{ 12, 60, 150, 190, 420 }) |width| for ([_]draw.Scale{ .one, .{ .per120 = 180 } }) |scale| {
        var fonts: text.Fonts = .{};
        _ = try fonts.addVariable(fonts_mod.inter_variable, &.{.wght(400)});
        var one: harness.Harness = undefined;
        try one.init(std.testing.allocator, .{ .size = .{ width, 330 }, .scale = scale, .fonts = &fonts });
        defer one.deinit();
        var two: harness.Harness = undefined;
        try two.init(std.testing.allocator, .{ .size = .{ width, 330 }, .scale = scale, .fonts = &fonts });
        defer two.deinit();
        // The text changes, then the weight under the same text, then it goes back.
        for ([_]usize{ 1, 1, 99, 99, 99, 1 }, [_]f32{ 400, 400, 400, 800, 400, 437 }) |n, weight| {
            try fonts.vary(0, &.{.wght(weight)});
            const a = try one.frame(Lines.view, Lines{ .once = true, .n = n });
            const b = try two.frame(Lines.view, Lines{ .once = false, .n = n });
            try std.testing.expectEqualSlices(draw.DeviceRect, b.damage.items(), a.damage.items());
            try std.testing.expectEqualSlices(u32, two.pixels, one.pixels);
            try std.testing.expectEqual(b.list.commands.items.len, a.list.commands.items.len);
            for (b.list.commands.items, a.list.commands.items) |*want, *got| {
                try std.testing.expectEqual(want.*, got.*);
                const words = a.list.textOf(&got.text);
                try std.testing.expectEqualStrings(b.list.textOf(&want.text), words);
                if (std.mem.endsWith(u8, words, text.ellipsis)) cut += 1 else shown_whole += 1;
            }
        }
    };
    try std.testing.expect(cut > 100 and shown_whole > 100);
}
