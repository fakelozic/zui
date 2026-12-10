//! Tempo's two screens, Focus and Tasks, immediate mode: each frame lays out and draws everything
//! into the GPU batch from the state and a set of springs, and records where the touchable things
//! are for the next touch. Nothing here allocates.
//!
//! Interaction rules (interaction-intent):
//! - Buttons act on release while still over them; sliding off cancels.
//! - A tap on a reminder acts at once (it becomes the focus task); a double tap layers "high
//!   priority" on top, so nothing ever waits out a double-tap window.
//! - Press and hold a reminder: it presses in, then at 270 ms the card lifts out of a blurred,
//!   dimmed backdrop and a menu blooms. Without lifting, slide onto an item (a detent each time
//!   the highlight moves) and let go to choose it; slide away to choose nothing. A quick lift
//!   leaves the menu open to tap.
//! - Swipes commit past a threshold the finger can feel and back out when reversed.
//! - Dragging a reminder by its grip reorders it live; near the list's ends the list scrolls,
//!   faster the closer the finger is to the edge.
//! - Destructive and clearing actions act at once and offer Undo; resetting the timer and
//!   clearing completed reminders need a 600 ms hold instead of a confirm dialog.

const std = @import("std");
const c = @import("c");
const motion = @import("motion.zig");
const Anim = motion.Anim;
const color = @import("color.zig");
const Color = color.Color;
const theme = @import("theme.zig");
const Palette = theme.Palette;
const gpu = @import("gpu.zig");
const Batch = gpu.Batch;
const gu = @import("glass_upgrade.zig");
const text_mod = @import("text.zig");
const Text = text_mod.Text;
const Style = text_mod.Style;
const state_mod = @import("state.zig");
const State = state_mod.State;
const Mode = state_mod.Mode;
const Tab = state_mod.Tab;
const Priority = state_mod.Priority;
const Tag = state_mod.Tag;
const perf_mod = @import("perf.zig");
const Perf = perf_mod.Perf;
const jni = @import("jni.zig");
const Haptic = jni.Haptic;
const intent = @import("intent.zig");
const Section = intent.Section;

const tau = std.math.pi * 2.0;
const ms = std.time.ns_per_ms;
const max_tasks = state_mod.max_tasks;
const clear: Color = .{ 0, 0, 0, 0 };

pub const Hit = enum(u8) {
    none,
    theme,
    perf,
    panel,
    hold_hz,
    seg,
    dial,
    reset,
    primary,
    skip,
    now_card,
    nav_focus,
    nav_tasks,
    fab,
    filter,
    section,
    clear_done,
    row,
    check,
    play,
    grip,
    toast,
    undo,
    banner,
    banner_done,
    banner_snooze,
    menu_scrim,
    menu_item,
    sheet_scrim,
    sheet,
    sheet_close,
    field,
    quick_fill,
    due_chip,
    prio_chip,
    tag_chip,
    add,
};

const HitRec = struct {
    /// x0, y0, x1, y1.
    r: [4]f32 = @splat(0),
    id: Hit = .none,
    idx: u8 = 0,

    fn same(a: HitRec, b: HitRec) bool {
        return a.id == b.id and a.idx == b.idx;
    }

    fn contains(h: HitRec, x: f32, y: f32, slop: f32) bool {
        return x >= h.r[0] - slop and x < h.r[2] + slop and y >= h.r[1] - slop and y < h.r[3] + slop;
    }
};

const Gesture = struct {
    x0: f32 = 0,
    y0: f32 = 0,
    x: f32 = 0,
    y: f32 = 0,
    last_y: f32 = 0,
    t0: u64 = 0,
    hit: HitRec = .{},
    kind: enum { pending, scroll, swipe, dial, reorder, hold, menu, dead } = .pending,
    /// The finger stopped a moving list: not a tap.
    caught: bool = false,
    crossed: bool = false,
    last_minute: u8 = 0,
    /// The reminder under the finger (its stable slot), for row gestures.
    slot: u8 = 0,
};

/// Per reminder, by stable slot (`Ui.ids` maps list position to slot), so animations follow a
/// reminder through reorders, deletions and Undo.
const RowFx = struct {
    swipe: Anim = .init(0, .{ .duration = 0.42, .bounce = 0.12 }, 0.3),
    /// 0 open, 1 done: the check springs in with a little overshoot.
    done_t: Anim = .init(0, .{ .duration = 0.4, .bounce = 0.32 }, 0.002),
    /// 1 shown, 0 filtered out or collapsed.
    vis: Anim = .init(1, .{ .duration = 0.36, .bounce = 0 }, 0.002),
    /// Content y: rows glide to new places.
    y: Anim = .init(0, .{ .duration = 0.44, .bounce = 0.1 }, 0.4),
    now_t: Anim = .init(0, .{ .duration = 0.3, .bounce = 0 }, 0.002),
    lift: Anim = .init(0, .{ .duration = 0.32, .bounce = 0.2 }, 0.002),
    placed: bool = false,
    /// A reminder just checked off stays in its section for a moment, so the check is seen.
    linger_until: u64 = 0,
    linger_sec: Section = .today,
};

const Ghost = struct {
    active: bool = false,
    title: [state_mod.title_cap]u8 = undefined,
    title_len: usize = 0,
    /// Content y and the section it was in.
    y: f32 = 0,
    height: Anim = .init(1, .{ .duration = 0.36, .bounce = 0 }, 0.002),
    slide: Anim = .init(0, .{ .duration = 0.3, .bounce = 0 }, 0.5),
};

const Toast = struct {
    msg: [96]u8 = undefined,
    len: usize = 0,
    until: u64 = 0,
    undo: bool = false,
    show: Anim = .init(0, .{ .duration = 0.42, .bounce = 0.18 }, 0.001),
};

const Banner = struct {
    active: bool = false,
    slot: u8 = 0,
    until: u64 = 0,
    t: Anim = .init(0, .{ .duration = 0.5, .bounce = 0.2 }, 0.001),
};

const menu_items = [_][]const u8{ "Focus now", "Snooze 15 min", "Move to tomorrow", "Cycle priority", "Delete reminder" };

const Menu = struct {
    open: bool = false,
    slot: u8 = 0,
    t: Anim = .init(0, .{ .duration = 0.42, .bounce = 0.2 }, 0.001),
    /// The highlight pill's position (in items) and opacity.
    hl: Anim = .init(0, .{ .duration = 0.24, .bounce = 0.16 }, 0.002),
    hl_a: Anim = .init(0, .{ .duration = 0.16, .bounce = 0 }, 0.002),
    item: ?u8 = null,
    /// The finger is down (from the long press, or a new press while open).
    drag: bool = false,
    moved: bool = false,
    from_scrim: bool = false,
    /// The row's screen rect when it opened (x, y, w, h), and the menu's place.
    anchor: [4]f32 = @splat(0),
    x: f32 = 0,
    y: f32 = 0,
    below: bool = true,
};

const Drag = struct {
    slot: u8,
    origin: usize,
    /// Finger y minus the row's top, and the finger's screen y.
    grab: f32,
    y: f32,
    sec: Section,
};

const Holding = struct {
    id: Hit,
    t0: u64,
    rose: bool = false,
    done: bool = false,
};

const due_chips = [_][]const u8{ "+1m", "+15m", "+1h", "Tomorrow", "Anytime" };
const quick_fills = [_][]const u8{ "Drink water", "Review PRs", "Walk outside", "Email team" };
const prio_names = [_][]const u8{ "None", "Low", "Medium", "High" };
const tag_names = [_][]const u8{ "Inbox", "Work", "Personal" };
const filter_names = [_][]const u8{ "All", "Inbox", "Work", "Personal" };
const section_names = [_][]const u8{ "TODAY", "UPCOMING", "COMPLETED" };

/// What the app should do on the UI's behalf after a touch or frame.
pub const Effects = struct {
    haptic: ?Haptic = null,
    /// Show (true) or hide (false) the soft keyboard.
    ime: ?bool = null,
    save: bool = false,
};

const Undo = struct { st: State, ids: [max_tasks]u8 };

pub const Ui = struct {
    st: State,
    ids: [max_tasks]u8 = blk: {
        var a: [max_tasks]u8 = undefined;
        for (&a, 0..) |*v, i| v.* = @intCast(i);
        break :blk a;
    },
    rows: [max_tasks]RowFx = @splat(.{}),
    undo: ?Undo = null,

    w: f32 = 1080,
    h: f32 = 2400,
    dp: f32 = 2.5,
    top: f32 = 0,
    bottom: f32 = 0,
    /// The soft keyboard's height, pixels (0 while hidden).
    ime: f32 = 0,
    /// The display's refresh rate the app asked for.
    target_hz: f32 = 60,
    /// The local zone's offset from UTC, ms, and the wall clock, as of the last tick or frame.
    tz: i64 = 0,
    wall: i64 = 0,

    theme_t: Anim = .init(0, .{ .duration = 0.6, .bounce = 0 }, 0.001),
    mode_w: [3]Anim = .{ .init(1, .{ .duration = 0.45 }, 0.001), .init(0, .{ .duration = 0.45 }, 0.001), .init(0, .{ .duration = 0.45 }, 0.001) },
    seg_x: Anim = .init(0, .{ .duration = 0.4, .bounce = 0.22 }, 0.001),
    sweep: Anim = .init(25.0 / 60.0, .{ .duration = 0.45, .bounce = 0.12 }, 0.0002),
    handle: Anim = .init(0, .{ .duration = 0.3, .bounce = 0.35 }, 0.001),
    pulse: Anim = .init(0, .{ .duration = 0.6, .bounce = 0.45 }, 0.001),
    panel: Anim = .init(0, .{ .duration = 0.38, .bounce = 0.12 }, 0.001),
    hold_knob: Anim = .init(0, .{ .duration = 0.3, .bounce = 0.3 }, 0.001),
    run_t: Anim = .init(0, .{ .duration = 0.4, .bounce = 0 }, 0.001),
    tab_t: Anim = .init(0, .{ .duration = 0.46, .bounce = 0.14 }, 0.001),
    fab_t: Anim = .init(0, .{ .duration = 0.42, .bounce = 0.3 }, 0.001),
    filter_x: Anim = .init(0, .{ .duration = 0.36, .bounce = 0.18 }, 0.2),
    filter_w: Anim = .init(0, .{ .duration = 0.36, .bounce = 0.18 }, 0.2),
    filter_placed: bool = false,
    sec_top: [3]Anim = @splat(.init(0, .{ .duration = 0.44, .bounce = 0.1 }, 0.4)),
    sec_h: [3]Anim = @splat(.init(0, .{ .duration = 0.44, .bounce = 0.1 }, 0.4)),
    sec_vis: [3]Anim = @splat(.init(0, .{ .duration = 0.36, .bounce = 0 }, 0.002)),
    sec_placed: [3]bool = @splat(false),
    sec_card: [3]f32 = @splat(0),
    chev: Anim = .init(1, .{ .duration = 0.32, .bounce = 0.2 }, 0.002),
    press: Anim = .init(0, .{ .duration = 0.18, .bounce = 0 }, 0.002),
    press_key: HitRec = .{},
    hold_fill: [2]Anim = @splat(.init(0, .{ .duration = 0.3, .bounce = 0 }, 0.002)),
    ghost: Ghost = .{},
    toast: Toast = .{},
    banner: Banner = .{},
    menu: Menu = .{},
    scroll: [2]motion.Scroller = .{ .{}, .{} },
    vel: motion.Velocity = .{},
    taps: intent.Taps = .{},
    holding: ?Holding = null,
    drag: ?Drag = null,
    last_build: u64 = 0,

    hold_hz: bool = false,
    /// The perf chip's reading, latched four times a second (see `header`).
    chip_us: f32 = 0,
    chip_ok: bool = true,
    chip_at: u64 = 0,
    perf_open: bool = false,
    dragging_dial: bool = false,

    sheet_open: bool = false,
    sheet_t: Anim = .init(0, .{ .duration = 0.46, .bounce = 0.1 }, 0.001),
    field: [state_mod.title_cap]u8 = undefined,
    field_len: usize = 0,
    caret_t0: u64 = 0,
    due_pick: u8 = 4,
    prio_pick: Priority = .none,
    tag_pick: Tag = .inbox,

    hits: [224]HitRec = undefined,
    hit_len: usize = 0,
    /// Touch areas are cut to this (the scroll viewport while its content is laid out).
    hit_clip: [4]f32 = .{ 0, 0, 1e6, 1e6 },
    /// Only the tab being shown takes touches.
    hits_on: bool = true,
    /// The dial's centre and radius as last laid out.
    dial_geo: [3]f32 = .{ 0, 0, 1 },
    /// Each reminder's row on screen as last drawn (x, y, w, h), by slot.
    row_rect: [max_tasks][4]f32 = @splat(@splat(0)),
    gesture: ?Gesture = null,
    fx: Effects = .{},

    /// This frame's colours and theme blend: tt 0..2, dk 0..1 (paper to carbon), fk 0..1 (to glass).
    pal: Palette = theme.light,
    accent: Color = .{ 0, 0, 0, 1 },
    tt: f32 = 0,
    dk: f32 = 0,
    fk: f32 = 0,
    fade: [4]f32 = .{ 0, 0, 0, 0 },
    /// The current tab layer's sideways offset and opacity.
    base_dx: f32 = 0,
    base_op: f32 = 1,
    vp_top: f32 = 0,
    nav_top: f32 = 0,

    pub fn init(st: State) Ui {
        var u: Ui = .{ .st = st };
        if (u.st.dark > 2) u.st.dark = 0;
        if (u.st.task_count > max_tasks) u.st.task_count = 0;
        u.st.fixCurrent();
        const m = @backingInt(st.mode);
        for (&u.mode_w, 0..) |*a, i| a.set(if (i == m) 1 else 0);
        u.seg_x.set(@floatFromInt(m));
        u.theme_t.set(@floatFromInt(u.st.dark));
        u.tab_t.set(@floatFromInt(@backingInt(st.tab)));
        u.fab_t.set(@floatFromInt(@backingInt(st.tab)));
        u.chev.set(@floatFromInt(st.completed_open));
        for (0..u.st.task_count) |i| {
            const f = &u.rows[u.ids[i]];
            f.done_t.set(@floatFromInt(u.st.tasks[i].done));
            f.now_t.set(if (u.st.current == @as(i8, @intCast(i))) 1 else 0);
        }
        u.run_t.set(if (st.run == .running) 1 else 0);
        return u;
    }

    pub fn resize(u: *Ui, w: f32, h: f32, dp: f32, top: f32, bottom: f32) void {
        u.w = w;
        u.h = h;
        u.dp = dp;
        u.top = top;
        u.bottom = bottom;
    }

    fn d(u: *const Ui, v: f32) f32 {
        return v * u.dp;
    }

    fn feel(u: *Ui, k: Haptic) void {
        if (u.fx.haptic) |have| if (@backingInt(have) >= @backingInt(k)) return;
        u.fx.haptic = k;
    }

    // ---------------------------------------------------------------------------------------
    // The list, keeping the slots in step with the state.

    fn indexOfSlot(u: *const Ui, slot: u8) ?usize {
        for (u.ids[0..u.st.task_count], 0..) |s, i| if (s == slot) return i;
        return null;
    }

    fn rowFx(u: *Ui, i: usize) *RowFx {
        return &u.rows[u.ids[i]];
    }

    fn listRemove(u: *Ui, i: usize) void {
        const n = u.st.task_count;
        if (i >= n) return;
        const slot = u.ids[i];
        var k = i;
        while (k + 1 < n) : (k += 1) u.ids[k] = u.ids[k + 1];
        u.ids[n - 1] = slot;
        u.st.removeTask(i);
    }

    fn listMove(u: *Ui, from: usize, to: usize) void {
        if (from >= u.st.task_count or to >= u.st.task_count or from == to) return;
        const slot = u.ids[from];
        if (from < to) {
            var k = from;
            while (k < to) : (k += 1) u.ids[k] = u.ids[k + 1];
        } else {
            var k = from;
            while (k > to) : (k -= 1) u.ids[k] = u.ids[k - 1];
        }
        u.ids[to] = slot;
        u.st.moveTask(from, to);
    }

    fn listAdd(u: *Ui, title: []const u8, prio: Priority, tag: Tag, due: i64) bool {
        const n = u.st.task_count;
        if (u.st.addTask(title, prio, tag, due) == null) return false;
        const slot = u.ids[n];
        var k = n;
        while (k > 0) : (k -= 1) u.ids[k] = u.ids[k - 1];
        u.ids[0] = slot;
        u.rows[slot] = .{};
        u.rows[slot].vis.set(0);
        return true;
    }

    fn snapshot(u: *Ui) void {
        u.undo = .{ .st = u.st, .ids = u.ids };
    }

    fn syncRows(u: *Ui, now: u64) void {
        u.st.fixCurrent();
        for (0..u.st.task_count) |i| {
            const f = u.rowFx(i);
            f.done_t.to(@floatFromInt(u.st.tasks[i].done), now);
            f.now_t.to(if (u.st.current == @as(i8, @intCast(i))) 1 else 0, now);
        }
    }

    fn rowSection(u: *const Ui, i: usize, now: u64, wall: i64) Section {
        const f = &u.rows[u.ids[i]];
        if (now < f.linger_until) return f.linger_sec;
        const tk = &u.st.tasks[i];
        return intent.sectionOf(tk.done == 1, tk.due_ms, wall, u.tz);
    }

    fn passesFilter(u: *const Ui, i: usize) bool {
        const ft = u.st.filter_tag;
        return ft == 0 or @backingInt(u.st.tasks[i].tag) == ft - 1;
    }

    // ---------------------------------------------------------------------------------------
    // Actions

    fn say(u: *Ui, now: u64, undo: bool, comptime fmt: []const u8, args: anytype) void {
        u.sayFor(now, undo, if (undo) 6000 else 3200, fmt, args);
    }

    fn sayFor(u: *Ui, now: u64, undo: bool, ms_long: u64, comptime fmt: []const u8, args: anytype) void {
        const s = std.fmt.bufPrint(&u.toast.msg, fmt, args) catch u.toast.msg[0..0];
        u.toast.len = s.len;
        u.toast.until = now + ms_long * ms;
        u.toast.undo = undo;
        u.toast.show.to(1, now);
        if (!undo) u.undo = null;
    }

    fn setMode(u: *Ui, m: Mode, now: u64) void {
        u.st.setMode(m);
        u.syncMode(now);
    }

    fn syncMode(u: *Ui, now: u64) void {
        const mi = @backingInt(u.st.mode);
        for (&u.mode_w, 0..) |*a, i| a.to(if (i == mi) 1 else 0, now);
        u.seg_x.to(@floatFromInt(mi), now);
        u.run_t.to(if (u.st.run == .running) 1 else 0, now);
    }

    fn setTab(u: *Ui, tab: Tab, now: u64) void {
        if (u.st.tab == tab) return;
        u.st.tab = tab;
        const v: f32 = @floatFromInt(@backingInt(tab));
        u.tab_t.to(v, now);
        u.fab_t.to(v, now);
        u.fx.save = true;
    }

    fn setCurrent(u: *Ui, i: usize, now: u64) void {
        u.st.current = @intCast(i);
        u.syncRows(now);
        u.fx.save = true;
    }

    fn cycleTheme(u: *Ui, now: u64) void {
        u.st.dark = (u.st.dark + 1) % 3;
        u.theme_t.to(@floatFromInt(u.st.dark), now);
        u.feel(.tick);
        u.fx.save = true;
    }

    fn activate(u: *Ui, h: HitRec, x: f32, y: f32, now: u64, wall: i64) void {
        switch (h.id) {
            .theme => u.cycleTheme(now),
            .perf => {
                u.perf_open = !u.perf_open;
                u.panel.to(if (u.perf_open) 1 else 0, now);
            },
            .hold_hz => {
                u.hold_hz = !u.hold_hz;
                u.hold_knob.to(if (u.hold_hz) 1 else 0, now);
                u.feel(.tick);
            },
            .seg => {
                const m: Mode = @fromBackingInt(@intCast(h.idx));
                if (m == u.st.mode) return;
                const was_on = u.st.run != .idle;
                if (was_on) u.snapshot();
                const name = modeName(u.st.mode);
                u.setMode(m, now);
                u.feel(.detent);
                if (was_on) u.say(now, true, "{s} session stopped", .{name});
                u.fx.save = true;
            },
            .primary => {
                switch (u.st.run) {
                    .idle, .paused => u.st.start(wall),
                    .running => u.st.pause(wall),
                }
                u.run_t.to(if (u.st.run == .running) 1 else 0, now);
                u.feel(.click);
                u.fx.save = true;
            },
            .skip => {
                u.snapshot();
                const from = u.st.mode;
                u.st.finish(false);
                u.syncMode(now);
                u.feel(.tick);
                u.say(now, true, "Skipped {s} \u{2192} {s}", .{ shortName(from), shortName(u.st.mode) });
                u.fx.save = true;
            },
            .dial => {
                // Double tap on the idle dial's face: five more minutes.
                if (u.st.run != .idle) return;
                const dx = x - u.dial_geo[0];
                const dy = y - u.dial_geo[1];
                if (dx * dx + dy * dy > (u.dial_geo[2] * 0.5) * (u.dial_geo[2] * 0.5)) return;
                if (u.taps.tap(1, now, x, y, u.d(40))) {
                    const mi = @backingInt(u.st.mode);
                    u.st.minutes[mi] = @min(u.st.minutes[mi] + 5, 60);
                    u.pulse.set(0);
                    u.pulse.toWith(0, 0, 4, now);
                    u.feel(.tick);
                    u.fx.save = true;
                }
            },
            .now_card => u.setTab(.tasks, now),
            .nav_focus => {
                u.feel(.detent);
                u.setTab(.focus, now);
            },
            .nav_tasks => {
                u.feel(.detent);
                u.setTab(.tasks, now);
            },
            .fab => u.openSheet(now),
            .filter => {
                if (u.st.filter_tag == h.idx) return;
                u.st.filter_tag = h.idx;
                u.feel(.detent);
                u.fx.save = true;
            },
            .section => {
                u.st.completed_open ^= 1;
                u.chev.to(@floatFromInt(u.st.completed_open), now);
                u.feel(.detent);
                u.fx.save = true;
            },
            .row => {
                const i: usize = h.idx;
                if (i >= u.st.task_count) return;
                const slot = u.ids[i];
                // The tap acts now; a second one within 280 ms layers high priority on top.
                if (u.taps.tap(1000 + @as(u32, slot), now, x, y, u.d(24))) {
                    const tk = &u.st.tasks[i];
                    tk.priority = if (tk.priority == .high) .none else .high;
                    u.feel(.rise);
                    var short: [40]u8 = undefined;
                    if (tk.priority == .high)
                        u.say(now, false, "High priority \u{00B7} {s}", .{clip(&short, tk.name(), 24)})
                    else
                        u.say(now, false, "Priority cleared", .{});
                    u.fx.save = true;
                } else if (u.st.current != @as(i8, @intCast(i))) {
                    u.setCurrent(i, now);
                    u.feel(.detent);
                }
            },
            .check => u.toggleDone(h.idx, now, false),
            .play => {
                const i: usize = h.idx;
                if (i >= u.st.task_count or u.st.tasks[i].done == 1) return;
                u.setCurrent(i, now);
                if (u.st.run == .idle and u.st.mode != .focus) u.setMode(.focus, now);
                u.feel(.click);
                u.setTab(.focus, now);
            },
            .undo => u.restore(now),
            .toast => {},
            .banner => {
                u.dismissBanner(now);
                u.setTab(.tasks, now);
            },
            .banner_done => {
                if (u.indexOfSlot(u.banner.slot)) |i| {
                    if (u.st.tasks[i].done == 0) u.toggleDone(i, now, true);
                }
                u.dismissBanner(now);
            },
            .banner_snooze => {
                if (u.indexOfSlot(u.banner.slot)) |i| {
                    u.snapshot();
                    u.st.snoozeTask(i, wall + 15 * 60_000);
                    u.say(now, true, "Snoozed for 15 minutes", .{});
                    u.fx.save = true;
                }
                u.feel(.click);
                u.dismissBanner(now);
            },
            .sheet_scrim, .sheet_close => u.closeSheet(now),
            .field => u.fx.ime = true,
            .quick_fill => {
                const s = quick_fills[h.idx];
                @memcpy(u.field[0..s.len], s);
                u.field_len = s.len;
                u.caret_t0 = now;
                u.feel(.detent);
            },
            .due_chip => {
                u.due_pick = h.idx;
                u.feel(.detent);
            },
            .prio_chip => {
                u.prio_pick = @fromBackingInt(@intCast(h.idx));
                u.feel(.detent);
            },
            .tag_chip => {
                u.tag_pick = @fromBackingInt(@intCast(h.idx));
                u.feel(.detent);
            },
            .add => u.submitSheet(now, wall),
            else => {},
        }
    }

    fn restore(u: *Ui, now: u64) void {
        const un = u.undo orelse return;
        var was: [max_tasks]bool = @splat(false);
        for (u.ids[0..u.st.task_count]) |s| was[s] = true;
        u.st = un.st;
        u.ids = un.ids;
        u.undo = null;
        u.ghost.active = false;
        for (u.ids[0..u.st.task_count]) |s| if (!was[s]) {
            u.rows[s] = .{};
            u.rows[s].vis.set(0);
        };
        for (0..u.st.task_count) |i| u.rowFx(i).done_t.set(@floatFromInt(u.st.tasks[i].done));
        u.syncRows(now);
        u.syncMode(now);
        u.chev.to(@floatFromInt(u.st.completed_open), now);
        u.toast.show.to(0, now);
        u.toast.until = 0;
        u.feel(.tick);
        u.fx.save = true;
    }

    fn toggleDone(u: *Ui, i: usize, now: u64, with_undo: bool) void {
        if (i >= u.st.task_count) return;
        const tk = &u.st.tasks[i];
        const f = u.rowFx(i);
        f.linger_sec = u.rowSection(i, now, u.wall);
        f.linger_until = now + 650 * ms;
        if (with_undo) u.snapshot();
        tk.done ^= 1;
        f.done_t.to(@floatFromInt(tk.done), now);
        u.feel(if (tk.done == 1) .click else .tick);
        if (with_undo) {
            var short: [40]u8 = undefined;
            u.say(now, true, "Completed \u{201C}{s}\u{201D}", .{clip(&short, tk.name(), 22)});
        }
        u.fx.save = true;
    }

    fn removeRow(u: *Ui, i: usize, now: u64, slide_from: f32) void {
        if (i >= u.st.task_count) return;
        u.snapshot();
        const name = u.st.tasks[i].name();
        const f = u.rowFx(i);
        u.ghost = .{ .active = true, .y = f.y.get(now) };
        @memcpy(u.ghost.title[0..name.len], name);
        u.ghost.title_len = name.len;
        u.ghost.slide.set(slide_from);
        u.ghost.slide.to(-u.w, now);
        u.ghost.height.set(1);
        u.ghost.height.to(0, now);
        u.listRemove(i);
        u.syncRows(now);
        var short: [40]u8 = undefined;
        u.say(now, true, "Deleted \u{201C}{s}\u{201D}", .{clip(&short, u.ghost.title[0..u.ghost.title_len], 22)});
        u.fx.save = true;
    }

    fn openSheet(u: *Ui, now: u64) void {
        u.sheet_open = true;
        u.sheet_t.to(1, now);
        u.field_len = 0;
        u.due_pick = 4;
        u.prio_pick = .none;
        u.tag_pick = if (u.st.filter_tag > 0) @fromBackingInt(@intCast(u.st.filter_tag - 1)) else .inbox;
        u.caret_t0 = now;
        u.fx.ime = true;
        u.feel(.tick);
    }

    fn closeSheet(u: *Ui, now: u64) void {
        if (!u.sheet_open) return;
        u.sheet_open = false;
        u.sheet_t.to(0, now);
        u.fx.ime = false;
    }

    fn submitSheet(u: *Ui, now: u64, wall: i64) void {
        const title = std.mem.trim(u8, u.field[0..u.field_len], " ");
        if (title.len == 0) {
            u.feel(.tick);
            return;
        }
        const due: i64 = switch (u.due_pick) {
            0 => wall + 60_000,
            1 => wall + 15 * 60_000,
            2 => wall + 60 * 60_000,
            3 => intent.atLocal(wall, u.tz, 1, 9 * 60),
            else => 0,
        };
        if (!u.listAdd(title, u.prio_pick, u.tag_pick, due)) {
            u.say(now, false, "The list is full \u{00B7} clear some first", .{});
            u.feel(.tick);
            return;
        }
        u.syncRows(now);
        if (u.st.filter_tag != 0 and u.st.filter_tag != @backingInt(u.tag_pick) + 1) u.st.filter_tag = 0;
        u.scroll[1].pos = 0;
        u.scroll[1].mode = .idle;
        var short: [40]u8 = undefined;
        u.say(now, false, "Added \u{201C}{s}\u{201D}", .{clip(&short, title, 24)});
        u.feel(.confirm);
        u.fx.save = true;
        u.closeSheet(now);
    }

    fn showBanner(u: *Ui, slot: u8, now: u64) void {
        u.banner.active = true;
        u.banner.slot = slot;
        u.banner.until = now + 12 * std.time.ns_per_s;
        u.banner.t.to(1, now);
        u.feel(.confirm);
    }

    fn dismissBanner(u: *Ui, now: u64) void {
        u.banner.active = false;
        u.banner.until = 0;
        u.banner.t.to(0, now);
    }

    fn openMenu(u: *Ui, slot: u8, now: u64) void {
        const r = u.row_rect[slot];
        u.menu = .{ .open = true, .slot = slot, .drag = true, .anchor = r };
        u.menu.t.set(0);
        u.menu.t.to(1, now);
        const mh = u.menuHeight();
        const place = intent.placeMenu(r[1], r[1] + r[3], mh, u.d(10), u.top + u.d(12), u.h - u.bottom - u.d(12));
        u.menu.y = place.y;
        u.menu.below = place.below;
        u.menu.x = r[0] + u.d(4);
        u.press.to(0, now);
        u.feel(.pop);
    }

    fn closeMenu(u: *Ui, now: u64) void {
        u.menu.open = false;
        u.menu.drag = false;
        u.menu.t.to(0, now);
        u.menu.hl_a.to(0, now);
    }

    fn menuHeight(u: *const Ui) f32 {
        return u.d(52) * menu_items.len + u.d(12);
    }

    fn menuWidth(u: *const Ui) f32 {
        return @min(u.d(252), u.w - u.d(48));
    }

    fn menuItemAt(u: *const Ui, x: f32, y: f32) ?u8 {
        const mw = u.menuWidth();
        if (x < u.menu.x or x > u.menu.x + mw) return null;
        const rel = y - u.menu.y - u.d(6);
        if (rel < 0 or rel >= u.d(52) * menu_items.len) return null;
        return @intFromFloat(@floor(rel / u.d(52)));
    }

    fn menuTrack(u: *Ui, x: f32, y: f32, now: u64) void {
        const item = u.menuItemAt(x, y);
        if (item != u.menu.item) {
            if (item) |k| {
                if (u.menu.item == null) u.menu.hl.set(@floatFromInt(k)) else u.menu.hl.to(@floatFromInt(k), now);
                u.feel(.detent);
            }
            u.menu.item = item;
            u.menu.hl_a.to(if (item != null) 1 else 0, now);
        }
    }

    fn menuCommit(u: *Ui, k: u8, now: u64, wall: i64) void {
        u.closeMenu(now);
        u.feel(.click);
        const i = u.indexOfSlot(u.menu.slot) orelse return;
        const tk = &u.st.tasks[i];
        var short: [40]u8 = undefined;
        switch (k) {
            0 => {
                u.setCurrent(i, now);
                if (u.st.run == .idle) {
                    if (u.st.mode != .focus) u.setMode(.focus, now);
                    u.st.start(wall);
                    u.syncMode(now);
                }
                u.setTab(.focus, now);
                u.say(now, false, "Focusing on \u{201C}{s}\u{201D}", .{clip(&short, tk.name(), 22)});
            },
            1 => {
                u.snapshot();
                u.st.snoozeTask(i, wall + 15 * 60_000);
                u.say(now, true, "Snoozed for 15 minutes", .{});
            },
            2 => {
                u.snapshot();
                const minute: i64 = if (tk.due_ms > 0) @divFloor(@mod(tk.due_ms + u.tz, intent.day_ms), 60_000) else 9 * 60;
                u.st.snoozeTask(i, intent.atLocal(wall, u.tz, 1, minute));
                u.say(now, true, "Moved to tomorrow", .{});
            },
            3 => {
                const p = u.st.cyclePriority(i);
                u.say(now, false, "Priority \u{00B7} {s}", .{prio_names[@backingInt(p)]});
            },
            4 => u.removeRow(i, now, 0),
            else => {},
        }
        u.fx.save = true;
    }

    /// Back: closes what's open, then returns to Focus; false when there was nothing to do.
    pub fn back(u: *Ui, now: u64) bool {
        if (u.drag != null or u.gesture != null) u.cancel(now);
        if (u.sheet_open) {
            u.closeSheet(now);
            return true;
        }
        if (u.menu.open) {
            u.closeMenu(now);
            return true;
        }
        if (u.perf_open) {
            u.perf_open = false;
            u.panel.to(0, now);
            return true;
        }
        if (u.banner.active) {
            u.dismissBanner(now);
            return true;
        }
        if (u.toast.show.target > 0) {
            u.toast.show.to(0, now);
            u.toast.until = 0;
            return true;
        }
        if (u.st.tab == .tasks) {
            u.setTab(.focus, now);
            return true;
        }
        return false;
    }

    /// Back would be used by the app (so the key's down is claimed too).
    pub fn hasOverlay(u: *const Ui) bool {
        return u.sheet_open or u.menu.open or u.perf_open or u.banner.active or u.toast.show.target > 0 or u.st.tab == .tasks;
    }

    /// Typing into the Quick-Add field. True when the key was used.
    pub fn keyInput(u: *Ui, code: i32, shift: bool, now: u64, wall: i64) bool {
        if (!u.sheet_open) return false;
        u.caret_t0 = now;
        switch (code) {
            intent.key.enter => u.submitSheet(now, wall),
            intent.key.del => intent.backspace(&u.field, &u.field_len),
            intent.key.escape => u.closeSheet(now),
            else => {
                const ch = intent.keyChar(code, shift) orelse return false;
                if (!intent.typeInto(&u.field, &u.field_len, ch)) u.feel(.tick);
            },
        }
        return true;
    }

    /// Time passing: the session running out, reminders coming due, presses becoming holds.
    /// Applies the notification buttons pressed while Tempo was away (`State.applyActions`) and
    /// lets the rows follow. Returns how many applied.
    pub fn applyActions(u: *Ui, text: []const u8, now: u64) usize {
        const n = u.st.applyActions(text);
        if (n > 0) {
            u.syncRows(now);
            u.fx.save = true;
        }
        return n;
    }

    pub fn tick(u: *Ui, now: u64, wall: i64) void {
        const tm = localTime(wall);
        u.tz = @as(i64, tm.tm_gmtoff) * 1000;
        u.wall = wall;

        if (u.st.due(wall)) {
            const was = u.st.mode;
            u.st.finish(true);
            u.syncMode(now);
            u.syncRows(now);
            u.pulse.set(0);
            u.pulse.toWith(0, 0, 6, now);
            u.feel(.confirm);
            u.fx.save = true;
            if (was == .focus) {
                u.say(now, false, "Focus done \u{00B7} {d} today. Take {d} min.", .{ u.st.sessions, u.st.minutes[@backingInt(u.st.mode)] });
            } else u.say(now, false, "Break over \u{00B7} ready when you are", .{});
        }

        if (u.st.nextDueTask(wall)) |i| {
            u.st.tasks[i].alerted = 1;
            u.showBanner(u.ids[i], now);
            u.fx.save = true;
        }

        if (u.gesture) |*g| {
            if (g.kind == .pending and g.hit.id == .row and !g.caught and now >= g.t0 + intent.long_press_ns) {
                g.kind = .menu;
                u.openMenu(g.slot, now);
            }
            if (g.kind == .hold) if (u.holding) |*hd| {
                const el = now -| hd.t0;
                if (!hd.rose and el >= intent.hold_ns / 2) {
                    hd.rose = true;
                    u.feel(.rise);
                }
                if (!hd.done and el >= intent.hold_ns) {
                    hd.done = true;
                    u.commitHold(hd.id, now);
                }
            };
        }
    }

    fn commitHold(u: *Ui, id: Hit, now: u64) void {
        const k: usize = if (id == .reset) 0 else 1;
        u.hold_fill[k].set(1);
        u.hold_fill[k].to(0, now + 0 * ms);
        u.feel(.confirm);
        switch (id) {
            .reset => {
                u.snapshot();
                u.st.reset();
                u.syncMode(now);
                u.say(now, true, "Timer reset", .{});
            },
            .clear_done => {
                u.snapshot();
                var n: usize = 0;
                var i: usize = 0;
                while (i < u.st.task_count) {
                    if (u.st.tasks[i].done == 1) {
                        u.listRemove(i);
                        n += 1;
                    } else i += 1;
                }
                u.syncRows(now);
                u.say(now, true, "Cleared {d} completed", .{n});
            },
            else => {},
        }
        u.fx.save = true;
    }

    fn cancelHold(u: *Ui, now: u64, hint: bool) void {
        const hd = u.holding orelse return;
        u.holding = null;
        if (hd.done) return;
        const k: usize = if (hd.id == .reset) 0 else 1;
        const p = holdEase(@as(f32, @floatFromInt(now -| hd.t0)) / @as(f32, @floatFromInt(intent.hold_ns)));
        u.hold_fill[k].set(p);
        u.hold_fill[k].to(0, now);
        if (hint) u.sayFor(now, false, 1600, "{s}", .{if (hd.id == .reset) "Hold to reset" else "Hold to clear completed"});
    }

    /// When the screen must change next without any touch.
    pub fn nextWakeNs(u: *const Ui, now: u64, wall: i64) ?u64 {
        var best: ?u64 = null;
        const Min = struct {
            fn take(b: *?u64, v: u64) void {
                b.* = if (b.*) |x| @min(x, v) else v;
            }
        };
        if (u.st.run == .running) {
            const left = u.st.remainingMs(wall);
            const into: i64 = @mod(left, 1000);
            const wait_ms: i64 = if (into == 0) 1000 else into;
            Min.take(&best, @as(u64, @intCast(wait_ms)) * ms + 2 * ms);
        }
        if (u.toast.until > 0) Min.take(&best, u.toast.until -| now);
        if (u.banner.until > 0) Min.take(&best, u.banner.until -| now);
        if (u.st.nextReminderMs(wall)) |r| Min.take(&best, @as(u64, @intCast(@max(r, 0))) * ms + 5 * ms);
        // Due labels ("In 14m") turn over with the minute.
        if (u.st.tab == .tasks) Min.take(&best, @as(u64, @intCast(60_000 - @mod(wall, 60_000))) * ms + 20 * ms);
        if (u.sheet_open) {
            const period = 530 * ms;
            Min.take(&best, period - (now -| u.caret_t0) % period);
        }
        if (u.gesture) |g| if (g.kind == .pending and g.hit.id == .row)
            Min.take(&best, (g.t0 + intent.long_press_ns) -| now);
        return best;
    }

    // ---------------------------------------------------------------------------------------
    // Touch

    fn hitAt(u: *const Ui, x: f32, y: f32) HitRec {
        var i = u.hit_len;
        while (i > 0) {
            i -= 1;
            if (u.hits[i].contains(x, y, 0)) return u.hits[i];
        }
        return .{};
    }

    fn pressable(h: HitRec) bool {
        return switch (h.id) {
            .none, .panel, .dial, .toast, .banner, .menu_scrim, .sheet_scrim, .sheet, .grip => false,
            else => true,
        };
    }

    fn pressK(u: *const Ui, h: HitRec, now: u64) f32 {
        if (!u.press_key.same(h)) return 0;
        return std.math.clamp(u.press.get(now), 0, 1);
    }

    fn pressStart(u: *Ui, h: HitRec, now: u64) void {
        u.press_key = h;
        u.press.set(0);
        u.press.to(1, now);
    }

    pub fn down(u: *Ui, x: f32, y: f32, now: u64) void {
        var g: Gesture = .{ .x0 = x, .y0 = y, .x = x, .y = y, .last_y = y, .t0 = now };
        const tab: usize = @backingInt(u.st.tab);
        const sc = &u.scroll[tab];
        if (sc.mode == .fling or sc.mode == .spring) {
            const fast = sc.mode == .spring or @abs(sc.decay.velocity(now)) > 150;
            sc.grab(now);
            sc.mode = .idle;
            g.caught = fast;
        }
        u.vel.reset();
        u.vel.add(now, -y);
        g.hit = u.hitAt(x, y);

        if (u.menu.open) {
            // Tap-to-choose: press, slide and release work again.
            g.kind = .menu;
            u.menu.drag = true;
            u.menu.moved = false;
            u.menu.from_scrim = g.hit.id != .menu_item;
            u.menuTrack(x, y, now);
            u.gesture = g;
            return;
        }

        switch (g.hit.id) {
            .dial => if (u.st.run == .idle) {
                const cx = u.dial_geo[0];
                const cy = u.dial_geo[1];
                const dist = @sqrt((x - cx) * (x - cx) + (y - cy) * (y - cy));
                const radius = u.dial_geo[2];
                if (dist > radius * 0.5 and dist < radius + u.d(10)) {
                    g.kind = .dial;
                    g.last_minute = u.st.minutes[@backingInt(u.st.mode)];
                    u.dragging_dial = true;
                    u.handle.to(1, now);
                    u.dialTo(&g, x, y, cx, cy, now);
                }
            },
            .reset, .clear_done => {
                g.kind = .hold;
                u.holding = .{ .id = g.hit.id, .t0 = now };
            },
            .row, .check, .play, .grip => {
                if (g.hit.idx < u.st.task_count) g.slot = u.ids[g.hit.idx];
                if (g.hit.id == .grip and !g.caught) {
                    g.kind = .reorder;
                    const r = u.row_rect[g.slot];
                    const i: usize = g.hit.idx;
                    u.drag = .{ .slot = g.slot, .origin = i, .grab = y - r[1], .y = y, .sec = u.rowSection(i, now, u.wall) };
                    u.rows[g.slot].lift.to(1, now);
                    u.feel(.tick);
                }
            },
            else => {},
        }
        if (!g.caught and pressable(g.hit) and g.kind != .reorder) u.pressStart(g.hit, now);
        u.gesture = g;
    }

    fn dialTo(u: *Ui, g: *Gesture, x: f32, y: f32, cx: f32, cy: f32, now: u64) void {
        var ang = std.math.atan2(x - cx, -(y - cy));
        if (ang < 0) ang += tau;
        var m: i32 = @intFromFloat(@round(ang / tau * 60));
        // Across twelve o'clock: hold at the end rather than wrap from 60 to 1.
        if (g.last_minute >= 45 and m < 15) m = 60;
        if (g.last_minute <= 15 and m > 45) m = 1;
        if (m == 0) m = if (g.last_minute > 30) 60 else 1;
        const mm: u8 = @intCast(std.math.clamp(m, 1, 60));
        if (mm != g.last_minute) {
            u.feel(.detent);
            g.last_minute = mm;
            u.st.minutes[@backingInt(u.st.mode)] = mm;
        }
        u.sweep.to(@as(f32, @floatFromInt(mm)) / 60.0, now);
    }

    pub fn move(u: *Ui, x: f32, y: f32, now: u64) void {
        const g = if (u.gesture) |*gp| gp else return;
        g.x = x;
        g.y = y;
        u.vel.add(now, -y);
        const dx = x - g.x0;
        const dy = y - g.y0;
        const slop = u.d(8);
        const tab: usize = @backingInt(u.st.tab);
        switch (g.kind) {
            .pending => if (dx * dx + dy * dy > slop * slop) {
                u.press.to(0, now);
                const rowish = g.hit.id == .row or g.hit.id == .check or g.hit.id == .play;
                if (rowish and @abs(dx) > @abs(dy) * 1.2) {
                    g.kind = .swipe;
                } else if (g.hit.id == .panel or g.hit.id == .hold_hz or g.hit.id == .toast or g.hit.id == .undo or
                    g.hit.id == .banner or g.hit.id == .banner_done or g.hit.id == .banner_snooze or
                    @backingInt(g.hit.id) >= @backingInt(Hit.sheet_scrim) or g.hit.id == .nav_focus or
                    g.hit.id == .nav_tasks or g.hit.id == .fab)
                {
                    g.kind = .dead;
                } else {
                    g.kind = .scroll;
                    u.scroll[tab].grab(now);
                    g.last_y = y;
                }
            },
            .scroll => {
                u.scroll[tab].drag(g.last_y - y);
                g.last_y = y;
            },
            .swipe => {
                const f = &u.rows[g.slot];
                const lim = u.w * 0.42;
                const off = if (@abs(dx) > lim) std.math.sign(dx) * (lim + motion.rubber(@abs(dx) - lim, u.w)) else dx;
                f.swipe.set(off);
                const over = @abs(off) > u.w * 0.28;
                if (over != g.crossed) {
                    g.crossed = over;
                    u.feel(if (over) .pop else .tick);
                }
            },
            .dial => u.dialTo(g, x, y, u.dial_geo[0], u.dial_geo[1], now),
            .reorder => if (u.drag) |*dr| {
                dr.y = y;
            },
            .hold => if (!g.hit.contains(x, y, u.d(16))) {
                g.kind = .dead;
                u.press.to(0, now);
                u.cancelHold(now, true);
            },
            .menu => {
                if (dx * dx + dy * dy > slop * slop) u.menu.moved = true;
                u.menuTrack(x, y, now);
            },
            .dead => {},
        }
    }

    pub fn up(u: *Ui, x: f32, y: f32, now: u64, wall: i64) void {
        const g = u.gesture orelse return;
        u.gesture = null;
        u.press.to(0, now);
        const tab: usize = @backingInt(u.st.tab);
        switch (g.kind) {
            .pending => {
                if (g.hit.contains(x, y, u.d(12)) and !g.caught) u.activate(g.hit, x, y, now, wall);
            },
            .scroll => u.scroll[tab].release(u.vel.get(now), now),
            .swipe => {
                const f = &u.rows[g.slot];
                const off = f.swipe.get(now);
                const i = u.indexOfSlot(g.slot) orelse return;
                if (off > u.w * 0.28) {
                    u.toggleDone(i, now, false);
                    f.swipe.to(0, now);
                } else if (off < -u.w * 0.28) {
                    f.swipe.set(0);
                    u.removeRow(i, now, off);
                } else f.swipe.to(0, now);
            },
            .dial => {
                u.dragging_dial = false;
                u.handle.to(0, now);
                u.fx.save = true;
            },
            .reorder => u.endDrag(now, false),
            .hold => u.cancelHold(now, true),
            .menu => {
                u.menu.drag = false;
                if (u.menu.item) |k| {
                    u.menuCommit(k, now, wall);
                } else if (u.menu.from_scrim and !u.menu.moved and g.hit.id == .menu_scrim) {
                    u.closeMenu(now);
                }
                // Otherwise (a quick lift after it opened, or let go away from the items): it
                // stays open, nothing chosen.
                u.menu.hl_a.to(0, now);
                u.menu.item = null;
            },
            .dead => {},
        }
    }

    fn endDrag(u: *Ui, now: u64, cancelled: bool) void {
        const dr = u.drag orelse return;
        u.drag = null;
        const f = &u.rows[dr.slot];
        f.lift.to(0, now);
        if (cancelled) {
            // Escape hatch: back where it started.
            if (u.indexOfSlot(dr.slot)) |i| u.listMove(i, @min(dr.origin, u.st.task_count - 1));
        }
        u.feel(.click);
        u.fx.save = true;
    }

    pub fn cancel(u: *Ui, now: u64) void {
        if (u.gesture) |g| {
            u.press.to(0, now);
            switch (g.kind) {
                .swipe => u.rows[g.slot].swipe.to(0, now),
                .scroll => u.scroll[@backingInt(u.st.tab)].release(0, now),
                .dial => {
                    u.dragging_dial = false;
                    u.handle.to(0, now);
                },
                .reorder => u.endDrag(now, true),
                .hold => u.cancelHold(now, false),
                .menu => {
                    u.menu.drag = false;
                    u.menu.item = null;
                    u.menu.hl_a.to(0, now);
                },
                else => {},
            }
        }
        u.gesture = null;
    }

    fn addHit(u: *Ui, r: [4]f32, id: Hit, idx: u8) void {
        if (!u.hits_on or u.hit_len == u.hits.len) return;
        const k = u.hit_clip;
        const box: [4]f32 = .{ @max(r[0], k[0]), @max(r[1], k[1]), @min(r[0] + r[2], k[2]), @min(r[1] + r[3], k[3]) };
        if (box[2] <= box[0] or box[3] <= box[1]) return;
        u.hits[u.hit_len] = .{ .r = box, .id = id, .idx = idx };
        u.hit_len += 1;
    }

    fn pressScale(u: *const Ui, id: Hit, idx: u8, now: u64, depth: f32) f32 {
        return 1 - depth * u.pressK(.{ .id = id, .idx = idx }, now);
    }

    // ---------------------------------------------------------------------------------------
    // Drawing helpers

    /// Back to the current layer's transform (its tab offset), no scale.
    fn reset(u: *const Ui, b: *Batch) void {
        b.resetTransform();
        b.dx = u.base_dx;
    }

    fn op(u: *const Ui, b: *Batch, a: f32) void {
        b.opacity = a * u.base_op;
    }

    fn circle(b: *Batch, cx: f32, cy: f32, r: f32, k: Color) void {
        b.rect(.{ cx - r, cy - r, r * 2, r * 2 }, r, k, false);
    }

    fn ring(b: *Batch, cx: f32, cy: f32, r: f32, w: f32, k: Color) void {
        b.box(.{ cx - r, cy - r, r * 2, r * 2 }, @splat(r), clear, k, w, false);
    }

    /// A card: an opaque surface, which turns into smoked frosted glass as the Frosted theme comes in.
    fn card(u: *const Ui, b: *Batch, r: [4]f32, radii: [4]f32, base: Color) void {
        if (u.fk > 0.002) {
            const g = gu.glassAt(u.tt);
            const tint = color.mix(base, g.surface, u.fk);
            b.glass(r, radii, tint, color.alpha(g.rim, u.fk), u.d(g.rim_dp), true);
        } else b.box(r, radii, base, clear, 0, true);
    }

    /// A floating pane over the content: always velvety chrome glass, in every theme.
    fn pane(u: *const Ui, b: *Batch, r: [4]f32, radius: f32) void {
        const g = gu.glassAt(u.tt);
        b.glassChrome(r, @splat(radius), g.chrome, g.rim, u.d(g.rim_dp), true);
    }

    fn checkMark(b: *Batch, cx: f32, cy: f32, s: f32, k: Color) void {
        b.line(cx - 4.6 * s, cy + 0.2 * s, cx - 1.4 * s, cy + 3.6 * s, 2.3 * s, k);
        b.line(cx - 1.4 * s, cy + 3.6 * s, cx + 5.0 * s, cy - 3.8 * s, 2.3 * s, k);
    }

    fn playIcon(u: *const Ui, b: *Batch, cx: f32, cy: f32, s: f32, k: Color) void {
        b.triangle(.{ cx - u.d(4.2) * s, cy - u.d(5.5) * s, u.d(10) * s, u.d(11) * s }, u.d(0.75) * s, k);
    }

    fn prioColor(u: *const Ui, p: Priority) Color {
        return switch (p) {
            .high => u.pal.accent[0],
            .medium => u.pal.amber,
            .low => u.pal.accent[2],
            .none => u.pal.muted,
        };
    }

    fn tagColor(u: *const Ui, tag: Tag) Color {
        return switch (tag) {
            .inbox => color.mix(u.pal.muted, u.pal.ink, 0.15),
            .work => u.pal.accent[2],
            .personal => u.pal.accent[1],
        };
    }

    fn modeWeights(u: *const Ui, now: u64) [3]f32 {
        var w: [3]f32 = undefined;
        var total: f32 = 0;
        for (0..3) |i| {
            w[i] = std.math.clamp(u.mode_w[i].get(now), 0, 1);
            total += w[i];
        }
        if (total < 1e-3) return .{ 1, 0, 0 };
        for (&w) |*v| v.* /= total;
        return w;
    }

    fn mixAccent(u: *Ui, pal: *const Palette, now: u64) Color {
        var lab: [3]f32 = .{ 0, 0, 0 };
        var total: f32 = 0;
        for (0..3) |i| {
            const wgt = std.math.clamp(u.mode_w[i].get(now), 0, 1);
            const l = color.toOklab(pal.accent[i]);
            for (0..3) |k| lab[k] += l[k] * wgt;
            total += wgt;
        }
        if (total < 1e-3) return pal.accent[0];
        for (&lab) |*v| v.* /= total;
        return color.fromOklab(lab, 1);
    }

    /// A capsule chip: `on` fills it with ink; returns its width.
    fn chip(u: *Ui, b: *Batch, t: *const Text, x: f32, y: f32, label: []const u8, dot: ?Color, on: f32, id: Hit, idx: u8, now: u64) f32 {
        const pal = &u.pal;
        const hgt = u.d(36);
        const lw = t.width(.label, label);
        const dot_w: f32 = if (dot != null) u.d(14) else 0;
        const cw = lw + dot_w + u.d(28);
        b.scaleAbout(u.pressScale(id, idx, now, 0.06), x + cw / 2, y + hgt / 2);
        const fill = color.mix(color.alpha(pal.ink, 0.06), pal.inverse, on);
        b.box(.{ x, y, cw, hgt }, @splat(hgt / 2), fill, color.alpha(pal.faint, 0.6 * (1 - on)), u.d(1), true);
        const ink = color.mix(pal.ink, pal.inverse_ink, on);
        if (dot) |k| circle(b, x + u.d(14) + u.d(3.5), y + hgt / 2, u.d(4), k);
        _ = t.draw(b, .label, x + u.d(14) + dot_w, t.baselineFor(.label, y + hgt / 2), ink, label);
        u.reset(b);
        u.addHit(.{ x - u.d(2), y - u.d(6), cw + u.d(4), hgt + u.d(12) }, id, idx);
        return cw;
    }

    // ---------------------------------------------------------------------------------------
    // The frame

    /// Whether any spring still moves at `now`. No side effects, so `build` asks again at its
    /// end: springs that the frame itself starts (the filter capsule, rows that a filter
    /// shows or hides) must keep frames coming, or the motion freezes on its first frame.
    fn springsActive(u: *Ui, now: u64) bool {
        var moving = false;
        inline for (.{ &u.theme_t, &u.seg_x, &u.handle, &u.pulse, &u.panel, &u.hold_knob, &u.run_t, &u.tab_t, &u.fab_t, &u.filter_x, &u.filter_w, &u.chev, &u.press, &u.sheet_t, &u.menu.t, &u.menu.hl, &u.menu.hl_a, &u.banner.t, &u.toast.show }) |a| {
            moving = a.active(now) or moving;
        }
        for (&u.mode_w) |*a| moving = a.active(now) or moving;
        for (&u.hold_fill) |*a| moving = a.active(now) or moving;
        for (0..3) |s| {
            moving = u.sec_top[s].active(now) or moving;
            moving = u.sec_h[s].active(now) or moving;
            moving = u.sec_vis[s].active(now) or moving;
        }
        for (&u.rows) |*f| {
            moving = f.swipe.active(now) or moving;
            moving = f.done_t.active(now) or moving;
            moving = f.vis.active(now) or moving;
            moving = f.y.active(now) or moving;
            moving = f.now_t.active(now) or moving;
            moving = f.lift.active(now) or moving;
        }
        return moving;
    }

    fn animate(u: *Ui, now: u64) bool {
        var moving = u.springsActive(now);
        for (&u.rows) |*f| {
            if (f.linger_until > 0) {
                if (now < f.linger_until) moving = true else f.linger_until = 0;
            }
        }
        if (u.ghost.active) {
            const h_on = u.ghost.height.active(now);
            const s_on = u.ghost.slide.active(now);
            if (!h_on and !s_on) u.ghost.active = false;
            moving = moving or h_on or s_on;
        }
        if (u.toast.until > 0 and now >= u.toast.until) {
            u.toast.until = 0;
            u.toast.show.to(0, now);
            moving = true;
        }
        if (u.banner.until > 0 and now >= u.banner.until) u.dismissBanner(now);
        for (&u.scroll) |*s| moving = s.update(now) or moving;
        // A finger resting on a reminder (it is pressing in), a hold filling, a drag.
        if (u.gesture) |g| {
            if (g.kind == .pending and g.hit.id == .row) moving = true;
            if (g.kind == .hold or g.kind == .reorder) moving = true;
        }
        return moving;
    }

    /// Builds the frame at `now` (the predicted present time). True while anything still moves.
    pub fn build(u: *Ui, b: *Batch, t: *const Text, perf: *const Perf, now: u64, wall: i64) bool {
        var moving = u.animate(now);
        const dt: f32 = if (u.last_build == 0) 0 else std.math.clamp(@as(f32, @floatFromInt(now -| u.last_build)) / 1e9, 0, 0.05);
        u.last_build = now;
        u.wall = wall;

        // The arc follows the session: what is set while idle, what is left while running.
        const left = u.st.remainingMs(wall);
        if (!u.dragging_dial) {
            const target: f32 = if (u.st.run == .idle)
                @as(f32, @floatFromInt(u.st.minutes[@backingInt(u.st.mode)])) / 60.0
            else
                @as(f32, @floatFromInt(left)) / 3_600_000.0;
            if (@abs(target - u.sweep.target) > 1e-5) u.sweep.to(target, now);
        }
        moving = u.sweep.active(now) or moving;

        u.tt = std.math.clamp(u.theme_t.get(now), 0, 2);
        u.pal = theme.at(u.tt);
        u.dk = std.math.clamp(u.tt, 0, 1);
        u.fk = std.math.clamp(u.tt - 1, 0, 1);
        u.accent = u.mixAccent(&u.pal, now);
        b.text_gamma = gu.textGamma(u.tt);
        u.hit_len = 0;

        const header_h = u.d(60);
        u.vp_top = u.top + header_h;
        u.nav_top = u.h - u.bottom - u.d(10) - u.d(60);
        u.fade = .{ u.vp_top, u.d(16), u.h, u.d(18) };

        // 1. The Frosted theme's restrained architectural room (analytical exp2 shader, no Kawase cost).
        if (u.fk > 0.002) {
            b.ambient = gu.ambient(u.modeWeights(now), u.w, u.h);
            b.markLowOnly();
            b.snapshotBlur();
            b.backdrop = u.fk;
        }

        // 2. Both tabs' content (one fades and slides out as the other comes in).
        if (u.drag) |dr| {
            const sc = &u.scroll[1];
            const v = intent.edgeScrollSpeed(dr.y, u.vp_top, u.nav_top, u.d(72), u.d(900));
            if (v != 0) {
                sc.mode = .idle;
                sc.pos = std.math.clamp(sc.pos + v * dt, 0, sc.max);
                moving = true;
            }
        }
        const tab_k = std.math.clamp(u.tab_t.get(now), -0.1, 1.1);
        const slide = u.d(36);
        inline for (.{ Tab.focus, Tab.tasks }) |tab| {
            const ti: usize = @backingInt(tab);
            const vis: f32 = if (tab == .focus) 1 - tab_k else tab_k;
            if (vis > 0.004) {
                u.base_dx = (if (tab == .focus) -tab_k else 1 - tab_k) * slide;
                u.base_op = std.math.clamp(vis, 0, 1);
                u.hits_on = u.st.tab == tab;
                b.opacity = u.base_op;
                u.reset(b);
                b.clip = .{ 0, u.vp_top, u.w, u.h };
                b.fade = true;
                u.hit_clip = .{ 0, u.vp_top, u.w, u.h };
                const sc = &u.scroll[ti];
                const y0 = u.vp_top - sc.pos;
                const content_h = if (tab == .focus) u.focusContent(b, t, now, wall, left, y0) else u.tasksContent(b, t, now, wall, y0);
                sc.setBounds(content_h - (u.h - u.vp_top), u.h - u.vp_top);
            }
        }
        u.base_dx = 0;
        u.base_op = 1;
        u.hits_on = true;
        b.opacity = 1;
        u.reset(b);
        u.hit_clip = .{ 0, 0, u.w, u.h };
        b.clip = .{ 0, 0, u.w, u.h };
        b.fade = false;

        // 3. The header stays; content scrolls under it and fades out before it.
        u.header(b, t, perf, now, tab_k);

        // 4. Everything that floats samples a live blur of all of the above.
        b.snapshotBlur();
        u.navBar(b, t, now, wall, tab_k);
        u.toastLayer(b, t, now);
        u.bannerLayer(b, t, now, wall);
        if (u.panel.get(now) > 0.002 or u.perf_open) u.perfPanel(b, t, perf, now);
        if (u.menu.open or u.menu.t.get(now) > 0.002) u.menuLayer(b, t, now, wall);
        if (u.sheet_open or u.sheet_t.get(now) > 0.002) u.sheetLayer(b, t, now);
        return moving or u.hold_hz or u.springsActive(now);
    }

    /// Soft glowing orbs on deep slate, in the session's colour, ocean and warm amber. They take
    /// the mode's colour as it changes, so the room itself says Focus or Break.
    fn backdrop(u: *Ui, b: *Batch, now: u64) void {
        _ = now;
        const pal = &u.pal;
        b.gradient(.{ 0, 0, u.w, u.h }, 0, pal.bg, color.mix(pal.bg, pal.surface, 0.9));
        const orbs = [_]struct { x: f32, y: f32, r: f32, s: f32, k: Color, a: f32 }{
            .{ .x = 0.16, .y = 0.27, .r = 150, .s = 70, .k = u.accent, .a = 0.62 },
            .{ .x = 0.92, .y = 0.5, .r = 165, .s = 80, .k = color.mix(pal.accent[2], u.accent, 0.15), .a = 0.5 },
            .{ .x = 0.28, .y = 0.84, .r = 140, .s = 70, .k = pal.amber, .a = 0.36 },
            .{ .x = 0.78, .y = 0.12, .r = 90, .s = 50, .k = color.mix(pal.accent[1], pal.accent[2], 0.5), .a = 0.32 },
        };
        for (orbs) |o| {
            const r = u.d(o.r);
            const cx = o.x * u.w;
            const cy = o.y * u.h;
            b.shadow(.{ cx - r, cy - r, r * 2, r * 2 }, r, u.d(o.s), color.alpha(o.k, o.a));
        }
        b.opacity = 1;
    }

    fn header(u: *Ui, b: *Batch, t: *const Text, perf: *const Perf, now: u64, tab_k: f32) void {
        const pal = &u.pal;
        const m = u.d(20);
        const cy = u.top + u.d(30);
        // Where am I: the title crossfades with the tab.
        const k = std.math.clamp(tab_k, 0, 1);
        b.opacity = 1 - k;
        b.dx = -k * u.d(12);
        _ = t.draw(b, .wordmark, m, t.baselineFor(.wordmark, cy) + u.d(1), pal.ink, "Tempo");
        b.opacity = k;
        b.dx = (1 - k) * u.d(12);
        _ = t.draw(b, .wordmark, m, t.baselineFor(.wordmark, cy) + u.d(1), pal.ink, "Reminders");
        b.opacity = 1;
        b.dx = 0;

        // Theme: a sun that turns into a moon that turns into a pane of frosted glass.
        const tr = u.d(22);
        const tx = u.w - m - tr;
        b.scaleAbout(u.pressScale(.theme, 0, now, 0.08), tx, cy);
        b.box(.{ tx - tr, cy - tr, tr * 2, tr * 2 }, @splat(tr), color.alpha(pal.surface, 1 - 0.75 * u.fk), color.alpha(color.mix(pal.faint, pal.glass_rim, u.fk), 0.8), u.d(1), true);
        const tt = u.tt;
        const sun_a = std.math.clamp(1 - tt, 0, 1);
        const moon_a = std.math.clamp(1 - @abs(tt - 1), 0, 1);
        const glass_a = std.math.clamp(tt - 1, 0, 1);
        if (sun_a > 0.01) {
            b.opacity = sun_a;
            t.drawIconScaled(b, .sun, tx, cy, 0.78 + 0.22 * sun_a, pal.ink);
        }
        if (moon_a > 0.01) {
            b.opacity = moon_a;
            t.drawIconScaled(b, .moon, tx, cy, 0.78 + 0.22 * moon_a, pal.ink);
        }
        if (glass_a > 0.01) {
            b.opacity = glass_a;
            t.drawIconScaled(b, .frost, tx, cy, 0.78 + 0.22 * glass_a, pal.ink);
        }
        b.opacity = 1;
        b.resetTransform();
        u.addHit(.{ tx - u.d(24), cy - u.d(24), u.d(48), u.d(48) }, .theme, 0);

        // Perf chip: the worst CPU time of the frames in the last quarter second, and a dot
        // that says whether they all made the display's budget (its real refresh rate, never
        // an assumed 90 Hz). Latched four times a second: readable, and it does not change
        // the blur under a full-screen scrim every frame.
        const budget_us = 1e6 / @max(u.target_hz, 30);
        if (u.chip_at == 0 or now -| u.chip_at >= 250 * std.time.ns_per_ms) {
            u.chip_at = now;
            const n = @min(perf.len, @as(usize, @intFromFloat(@ceil(u.target_hz / 4))));
            var worst: f32 = 0;
            var ok = true;
            for (0..n) |i| {
                worst = @max(worst, perf.recentCpu(i));
                ok = ok and perf.recentCpu(i) < budget_us and perf.recentGpu(i) < budget_us;
            }
            u.chip_us = worst;
            u.chip_ok = ok;
        }
        var buf: [32]u8 = undefined;
        const label = if (perf.len == 0) "perf" else std.fmt.bufPrint(&buf, "{d:.2} ms", .{u.chip_us / 1000}) catch "perf";
        const lw = t.width(.tiny, label);
        const chip_w = lw + u.d(30);
        const chip_h = u.d(32);
        const cx1 = tx - tr - u.d(12);
        const cx0 = cx1 - chip_w;
        b.scaleAbout(u.pressScale(.perf, 0, now, 0.06), cx0 + chip_w / 2, cy);
        const open = std.math.clamp(u.panel.get(now), 0, 1);
        const chip_bg = color.mix(color.alpha(pal.surface, 1 - 0.75 * u.fk), pal.inverse, open);
        const chip_ink = color.mix(pal.muted, pal.inverse_ink, open);
        b.box(.{ cx0, cy - chip_h / 2, chip_w, chip_h }, @splat(chip_h / 2), chip_bg, color.alpha(color.mix(pal.faint, pal.glass_rim, u.fk), 0.8 * (1 - open)), u.d(1), true);
        circle(b, cx0 + u.d(14), cy, u.d(3.5), if (u.chip_ok) pal.accent[1] else pal.danger);
        _ = t.draw(b, .tiny, cx0 + u.d(23), t.baselineFor(.tiny, cy), chip_ink, label);
        b.resetTransform();
        u.addHit(.{ cx0 - u.d(4), cy - u.d(24), chip_w + u.d(8), u.d(48) }, .perf, 0);
    }

    // ---------------------------------------------------------------------------------------
    // Focus

    /// Lays out and draws the Focus tab from `y0`; returns its height.
    fn focusContent(u: *Ui, b: *Batch, t: *const Text, now: u64, wall: i64, left_ms: i64, y0: f32) f32 {
        const pal = &u.pal;
        const m = u.d(20);
        var y = y0 + u.d(4);

        // Session kind: a segmented control whose thumb springs across.
        {
            const sh = u.d(48);
            const sw = u.w - 2 * m;
            u.card(b, .{ m, y, sw, sh }, @splat(sh / 2), pal.sunken);
            const seg_w = (sw - u.d(8)) / 3;
            const sx = std.math.clamp(u.seg_x.get(now), -0.2, 2.2);
            const thumb_x = m + u.d(4) + sx * seg_w;
            b.shadow(.{ thumb_x, y + u.d(5), seg_w, sh - u.d(8) }, (sh - u.d(8)) / 2, u.d(3), color.alpha(pal.shadow, 0.16 * (1 - u.fk)));
            b.rect(.{ thumb_x, y + u.d(4), seg_w, sh - u.d(8) }, (sh - u.d(8)) / 2, color.mix(pal.surface, color.alpha(pal.ink, 0.14), u.fk), true);
            const names = [_][]const u8{ "Focus", "Short break", "Long break" };
            for (names, 0..) |name, i| {
                const fi: f32 = @floatFromInt(i);
                const near = 1 - std.math.clamp(@abs(sx - fi), 0, 1);
                const cx = m + u.d(4) + seg_w * (fi + 0.5);
                b.scaleAbout(u.pressScale(.seg, @intCast(i), now, 0.05), cx, y + sh / 2);
                const ink = color.mix(pal.muted, pal.ink, near);
                const lw = t.width(.label, name);
                const x0 = cx - (lw + u.d(12)) / 2;
                circle(b, x0 + u.d(3), y + sh / 2, u.d(3.5), color.alpha(pal.accent[i], 0.55 + 0.45 * near));
                _ = t.draw(b, .label, x0 + u.d(12), t.baselineFor(.label, y + sh / 2), ink, name);
                u.reset(b);
                u.addHit(.{ cx - seg_w / 2, y, seg_w, sh }, .seg, @intCast(i));
            }
            y += sh + u.d(26);
        }

        // The dial.
        {
            const dia = @min(u.w - 2 * m, u.d(336));
            const R = dia / 2;
            const cx = u.w / 2;
            const cy = y + R;
            u.dial_geo = .{ cx + u.base_dx, cy, R };
            u.dial(b, t, now, left_ms, cx, cy, R);
            u.addHit(.{ cx - R, cy - R, dia, dia }, .dial, 0);
            y += dia + u.d(28);
        }

        // Hold-to-reset, start/pause, skip.
        {
            const cy = y + u.d(32);
            const cx = u.w / 2;
            const pw = u.d(184);
            const ph = u.d(64);
            const s = u.pressScale(.primary, 0, now, 0.045);
            b.scaleAbout(s, cx, cy);
            b.shadowUnder(.{ cx - pw / 2 + u.d(8), cy - ph / 2 + u.d(10), pw - u.d(16), ph }, ph / 2, u.d(12), color.alpha(u.accent, 0.34 * (1 - 0.6 * u.dk)), .{ cx - pw / 2, cy - ph / 2, pw, ph }, ph / 2);
            b.rect(.{ cx - pw / 2, cy - ph / 2, pw, ph }, ph / 2, u.accent, true);
            const label: []const u8 = switch (u.st.run) {
                .idle => if (u.st.mode == .focus) "Start focus" else "Start break",
                .running => "Pause",
                .paused => "Resume",
            };
            const lw = t.width(.button, label);
            const iw = u.d(16);
            const gap = u.d(8);
            // Slight optical left bias (-1 dp) balances the icon's open space against the solid word.
            const x0 = cx - (lw + iw + gap) / 2 - u.d(1);
            const ink = pal.on_accent;
            const rk = std.math.clamp(u.run_t.get(now), 0, 1);
            // Play morphs to pause via crisp optically centered atlas icons.
            if (1 - rk > 0.01) {
                u.op(b, 1 - rk);
                t.drawIconScaled(b, .play, x0 + iw / 2, cy, 0.85 + 0.15 * (1 - rk), ink);
            }
            if (rk > 0.01) {
                u.op(b, rk);
                t.drawIconScaled(b, .pause, x0 + iw / 2, cy, 0.85 + 0.15 * rk, ink);
            }
            u.op(b, 1);
            _ = t.draw(b, .button, x0 + iw + gap, t.baselineFor(.button, cy), ink, label);
            u.reset(b);
            u.addHit(.{ cx - pw / 2, cy - ph / 2, pw, ph }, .primary, 0);

            const r = u.d(28);
            const side = pw / 2 + u.d(22) + r;
            const reset_on = u.st.run != .idle;
            inline for (.{ Hit.reset, Hit.skip }, .{ -1.0, 1.0 }) |id, dir| {
                const bx = cx + side * dir;
                const enabled = id != .reset or reset_on;
                var fill: f32 = 0;
                if (id == .reset) {
                    fill = std.math.clamp(u.hold_fill[0].get(now), 0, 1);
                    if (u.holding) |hd| if (hd.id == .reset and !hd.done) {
                        fill = holdEase(@as(f32, @floatFromInt(now -| hd.t0)) / @as(f32, @floatFromInt(intent.hold_ns)));
                    };
                }
                b.scaleAbout(u.pressScale(id, 0, now, 0.06) - 0.04 * fill, bx, cy);
                u.op(b, if (enabled) 1 else 0.45);
                u.card(b, .{ bx - r, cy - r, r * 2, r * 2 }, @splat(r), pal.surface);
                ring(b, bx, cy, r, u.d(1), color.alpha(pal.faint, 0.8 * (1 - u.fk)));
                const ic = pal.ink;
                if (id == .reset) {
                    // Clean Lucide RotateCcw icon; around it, the hold's progress ring.
                    t.drawIcon(b, .reset, bx, cy, ic);
                    if (fill > 0.003) {
                        b.arc(bx, cy, r + u.d(5), u.d(3.5), 0, @max(fill * tau, 0.01), u.accent);
                    }
                } else {
                    t.drawIcon(b, .skip, bx, cy, ic);
                }
                u.op(b, 1);
                u.reset(b);
                if (enabled) u.addHit(.{ bx - r - u.d(4), cy - r - u.d(4), r * 2 + u.d(8), r * 2 + u.d(8) }, id, 0);
            }
            const hint_k = if (u.holding) |hd| (if (hd.id == .reset and !hd.done) @as(f32, 1) else 0) else 0;
            if (hint_k > 0) {
                u.op(b, 0.9);
                t.drawCentered(b, .tiny, cx - side, cy + r + u.d(22), u.accent, "Keep holding");
                u.op(b, 1);
            }
            y += u.d(64) + u.d(34);
        }

        // Now focusing on: the reminder sessions count towards.
        {
            const ch = u.d(76);
            const cw = u.w - 2 * m;
            const s = u.pressScale(.now_card, 0, now, 0.025);
            b.scaleAbout(s, m + cw / 2, y + ch / 2);
            u.card(b, .{ m, y, cw, ch }, @splat(u.d(24)), pal.surface);
            if (u.fk < 0.99) b.box(.{ m, y, cw, ch }, @splat(u.d(24)), clear, color.alpha(pal.faint, 0.5 * (1 - u.fk)), u.d(1), true);
            const px = m + u.d(20);
            _ = t.draw(b, .caps, px, y + u.d(27), pal.muted, "NOW FOCUSING ON");
            const ci = u.st.current;
            if (ci >= 0 and ci < u.st.task_count) {
                const tk = &u.st.tasks[@intCast(ci)];
                circle(b, px + u.d(5), y + u.d(52), u.d(5), u.prioColor(tk.priority));
                _ = t.drawFit(b, .body_med, px + u.d(18), t.baselineFor(.body_med, y + u.d(52)), pal.ink, tk.name(), cw - u.d(120));
                // Sessions planned and done.
                const est: usize = @max(tk.est, 1);
                const pip = u.d(7.2);
                const total_w = @as(f32, @floatFromInt(est)) * u.d(11);
                const rx = m + cw - u.d(48) - total_w;
                for (0..est) |k| {
                    const pxk = rx + @as(f32, @floatFromInt(k)) * u.d(11) + pip / 2;
                    if (k < tk.sessions) circle(b, pxk, y + u.d(52), pip / 2, u.accent) else ring(b, pxk, y + u.d(52), pip / 2, u.d(1.3), pal.faint);
                }
            } else {
                _ = t.draw(b, .body, px, t.baselineFor(.body, y + u.d(52)), pal.muted, "Pick a reminder to focus on");
            }
            // Optically centered chevron to the list.
            t.drawIcon(b, .chevron_right, m + cw - u.d(24), y + ch / 2, pal.muted);
            u.reset(b);
            u.addHit(.{ m, y, cw, ch }, .now_card, 0);
            y += ch + u.d(16);
        }

        // Today.
        {
            const ch = u.d(124);
            const cw = u.w - 2 * m;
            u.card(b, .{ m, y, cw, ch }, @splat(u.d(26)), pal.sunken);
            const px = m + u.d(22);
            var date_buf: [40]u8 = undefined;
            const date = todayLabel(&date_buf, wall);
            _ = t.draw(b, .caps, px, y + u.d(30), pal.muted, date);
            var sbuf: [24]u8 = undefined;
            const mins: i64 = @divFloor(u.st.focus_ms, 60_000);
            const stat = if (mins >= 60)
                std.fmt.bufPrint(&sbuf, "{d}h {d:0>2}m", .{ @divFloor(mins, 60), @mod(mins, 60) }) catch ""
            else
                std.fmt.bufPrint(&sbuf, "{d}m", .{mins}) catch "";
            const sw = t.draw(b, .stat, px - u.d(2), y + u.d(82), pal.ink, stat);
            _ = t.draw(b, .small, px + sw + u.d(8), y + u.d(82), pal.muted, "focused");

            const goal = u.st.goal;
            const pip = u.d(11);
            const gap = u.d(6);
            const row_w = @as(f32, @floatFromInt(goal)) * pip + @as(f32, @floatFromInt(goal - 1)) * gap;
            const rx = m + cw - u.d(22) - row_w;
            var gbuf: [32]u8 = undefined;
            const gl = std.fmt.bufPrint(&gbuf, "{d} of {d} sessions", .{ u.st.sessions, goal }) catch "";
            _ = t.draw(b, .small, m + cw - u.d(22) - t.width(.small, gl), y + u.d(82), pal.muted, gl);
            for (0..goal) |i| {
                const pxi = rx + @as(f32, @floatFromInt(i)) * (pip + gap) + pip / 2;
                const pyi = y + u.d(24);
                if (i < u.st.sessions) circle(b, pxi, pyi, pip / 2, pal.accent[0]) else ring(b, pxi, pyi, pip / 2, u.d(1.5), pal.faint);
            }
            if (u.st.sessions == 0) _ = t.draw(b, .small, px, y + u.d(106), pal.muted, "Your first session sets the pace.");
            y += ch;
        }
        // Room to scroll everything clear of the floating bar.
        return y - y0 + (u.h - u.nav_top) + u.d(28);
    }

    fn dial(u: *Ui, b: *Batch, t: *const Text, now: u64, left_ms: i64, cx: f32, cy: f32, R0: f32) void {
        const pal = &u.pal;
        const pulse = u.pulse.get(now);
        const R = R0 * (1 + 0.025 * pulse);
        const dark = u.dk;

        // A raised plate whose shadow carries the session's colour: a warm glow in the light, an
        // ember in the dark; in the Frosted theme, a disc of glass over the glowing room.
        const glow = color.mix(pal.shadow, u.accent, 0.5 + 0.3 * dark);
        if (u.fk < 0.99) b.shadowUnder(.{ cx - R, cy - R + u.d(10), R * 2, R * 2 }, R, u.d(20), color.alpha(glow, (0.26 + 0.2 * dark) * (1 - u.fk)), .{ cx - R, cy - R, R * 2, R * 2 }, R);
        u.card(b, .{ cx - R, cy - R, R * 2, R * 2 }, @splat(R), pal.surface);
        if (u.fk < 0.99) b.arc(cx, cy, R - u.d(0.5), u.d(1), 0, tau, color.alpha(pal.faint, 0.45 * (1 - u.fk)));

        const sweep = std.math.clamp(u.sweep.get(now), 0, 1);
        const sweep_ang = sweep * tau;

        // Sixty minute ticks; the ones the session covers light up.
        for (0..60) |i| {
            const fi: f32 = @floatFromInt(i);
            const a = fi / 60.0 * tau;
            const major = i % 5 == 0;
            const r_out = R - u.d(11);
            const r_in = r_out - (if (major) u.d(11) else u.d(5.5));
            const s = @sin(a);
            const co = @cos(a);
            const lit = a < sweep_ang - 0.001 or (i == 0 and sweep > 0);
            const k = if (lit) color.alpha(u.accent, if (major) 1 else 0.75) else if (major) pal.muted else pal.faint;
            b.line(cx + s * r_in, cy - co * r_in, cx + s * r_out, cy - co * r_out, if (major) u.d(2.2) else u.d(1.4), k);
        }
        const nr = R - u.d(36);
        inline for (.{ "0", "15", "30", "45" }, 0..) |label, i| {
            const a = @as(f32, @floatFromInt(i)) * tau / 4.0;
            // Fade quarter labels softly when the idle dial handle sits right over them (e.g. 30:00).
            var da = @abs(@mod(sweep_ang - a + std.math.pi, tau) - std.math.pi);
            if (u.st.run != .idle) da = std.math.pi;
            const vis = std.math.clamp((da - 0.14) / 0.16, 0, 1);
            if (vis > 0.01) {
                const nx = cx + @sin(a) * nr;
                const ny = cy - @cos(a) * nr;
                t.drawCentered(b, .tiny, nx, t.baselineFor(.tiny, ny), color.alpha(pal.muted, vis), label);
            }
        }

        const tr = R - u.d(56);
        const tw = u.d(12);
        b.arc(cx, cy, tr, tw, 0, tau, color.mix(pal.track, color.alpha(pal.ink, 0.12), u.fk));
        if (sweep > 0.0005) b.arc(cx, cy, tr, tw, 0, @max(sweep_ang, 0.001), u.accent);

        const hs = 1 + 0.22 * u.handle.get(now);
        const hx = cx + @sin(sweep_ang) * tr;
        const hy = cy - @cos(sweep_ang) * tr;
        const hr = u.d(13) * hs;
        if (u.st.run == .idle) {
            b.shadow(.{ hx - hr, hy - hr + u.d(3), hr * 2, hr * 2 }, hr, u.d(4), color.alpha(pal.shadow, 0.25 + 0.2 * dark));
            b.box(.{ hx - hr, hy - hr, hr * 2, hr * 2 }, @splat(hr), color.mix(pal.surface, pal.inverse, u.fk), u.accent, u.d(3.5), false);
        } else {
            circle(b, hx, hy, u.d(4), color.mix(pal.surface, pal.inverse, u.fk));
        }

        const head: []const u8 = switch (u.st.mode) {
            .focus => "Deep work",
            .short => "Breathe",
            .long => "Long rest",
        };
        t.drawCentered(b, .headline, cx, cy - u.d(44), u.accent, head);
        const secs: i64 = if (u.dragging_dial) @as(i64, u.st.minutes[@backingInt(u.st.mode)]) * 60 else @divFloor(left_ms + 999, 1000);
        var tb: [16]u8 = undefined;
        const time = std.fmt.bufPrint(&tb, "{d:0>2}:{d:0>2}", .{ @as(u64, @intCast(@divFloor(secs, 60))), @as(u64, @intCast(@mod(secs, 60))) }) catch "";
        t.drawCentered(b, .timer, cx, t.baselineFor(.timer, cy + u.d(8)), pal.ink, time);
        var cb: [64]u8 = undefined;
        const cap: []const u8 = switch (u.st.run) {
            .idle => if (u.dragging_dial) "Release to set" else "Drag the ring to set",
            .running => endsAt(&cb, u.st.end_ms),
            .paused => "Paused",
        };
        t.drawCentered(b, .small, cx, cy + u.d(58), pal.muted, cap);
    }

    // ---------------------------------------------------------------------------------------
    // Tasks

    fn tasksContent(u: *Ui, b: *Batch, t: *const Text, now: u64, wall: i64, y0: f32) f32 {
        const pal = &u.pal;
        const m = u.d(20);
        const cw = u.w - 2 * m;
        const row_h = u.d(70);
        const n = u.st.task_count;
        var y: f32 = u.d(2);

        // Live reorder: the dragged reminder takes the slot under its centre (within its
        // section); each change of slot is a detent.
        if (u.drag) |dr| u.reorderStep(dr, y0, row_h, now, wall);

        // Summary.
        {
            var overdue: usize = 0;
            for (u.st.tasks[0..n]) |tk| {
                if (tk.done == 0 and tk.due_ms > 0 and tk.due_ms <= wall) overdue += 1;
            }
            var sb: [64]u8 = undefined;
            const s = if (overdue > 0)
                std.fmt.bufPrint(&sb, "{d} to do \u{00B7} {d} overdue \u{00B7} {d} done", .{ u.st.activeCount(), overdue, u.st.doneCount() }) catch ""
            else
                std.fmt.bufPrint(&sb, "{d} to do \u{00B7} {d} done", .{ u.st.activeCount(), u.st.doneCount() }) catch "";
            _ = t.draw(b, .small, m + u.d(2), y0 + y + u.d(16), pal.muted, s);
            y += u.d(32);
        }

        // Filter chips, a highlight springing between them.
        {
            var x = m;
            var xs: [4]f32 = undefined;
            var ws: [4]f32 = undefined;
            for (filter_names, 0..) |name, i| {
                const lw = t.width(.label, name);
                const dot_w: f32 = if (i > 0) u.d(14) else 0;
                xs[i] = x;
                ws[i] = lw + dot_w + u.d(28);
                x += ws[i] + u.d(8);
            }
            const sel = @min(u.st.filter_tag, 3);
            if (!u.filter_placed) {
                u.filter_x.set(xs[sel]);
                u.filter_w.set(ws[sel]);
                u.filter_placed = true;
            } else {
                u.filter_x.to(xs[sel], now);
                u.filter_w.to(ws[sel], now);
            }
            const cy = y0 + y;
            const hgt = u.d(36);
            for (filter_names, 0..) |_, i| {
                b.box(.{ xs[i], cy, ws[i], hgt }, @splat(hgt / 2), color.alpha(pal.ink, 0.05 + 0.03 * u.fk), color.alpha(pal.faint, 0.6 * (1 - u.fk)), u.d(1), true);
            }
            b.rect(.{ u.filter_x.get(now), cy, u.filter_w.get(now), hgt }, hgt / 2, pal.inverse, true);
            const hx0 = u.filter_x.get(now);
            const hx1 = hx0 + u.filter_w.get(now);
            for (filter_names, 0..) |name, i| {
                const mid = xs[i] + ws[i] / 2;
                const on: f32 = if (mid > hx0 and mid < hx1) 1 else 0;
                b.scaleAbout(u.pressScale(.filter, @intCast(i), now, 0.06), mid, cy + hgt / 2);
                const ink = color.mix(pal.ink, pal.inverse_ink, on);
                var tx = xs[i] + u.d(14);
                if (i > 0) {
                    circle(b, tx + u.d(3.5), cy + hgt / 2, u.d(4), u.tagColor(@fromBackingInt(@intCast(i - 1))));
                    tx += u.d(14);
                }
                _ = t.draw(b, .label, tx, t.baselineFor(.label, cy + hgt / 2), ink, name);
                u.reset(b);
                u.addHit(.{ xs[i] - u.d(4), cy - u.d(6), ws[i] + u.d(8), hgt + u.d(12) }, .filter, @intCast(i));
            }
            y += hgt + u.d(18);
        }

        // Sections: target layout first (content coordinates), then drawing.
        var counts: [3]usize = @splat(0);
        var totals: [3]usize = @splat(0);
        for (0..n) |i| {
            const s = @backingInt(u.rowSection(i, now, wall));
            if (u.passesFilter(i)) totals[s] += 1;
        }
        const header_h = u.d(42);
        const empty_h = u.d(76);
        var card_top: [3]f32 = @splat(0);
        var card_h: [3]f32 = @splat(0);
        for (0..3) |s| {
            const sec: Section = @fromBackingInt(@intCast(s));
            const shown = switch (sec) {
                .today => true,
                .upcoming => totals[s] > 0,
                .completed => totals[s] > 0,
            };
            const open = sec != .completed or u.st.completed_open == 1;
            const rows_n: f32 = if (open) @floatFromInt(totals[s]) else 0;
            const body = if (totals[s] == 0 and sec == .today) empty_h else rows_n * row_h;
            if (!u.sec_placed[s]) {
                u.sec_top[s].set(y);
                u.sec_h[s].set(body);
                u.sec_vis[s].set(if (shown) 1 else 0);
                u.sec_placed[s] = true;
            } else {
                u.sec_top[s].to(y, now);
                u.sec_h[s].to(body, now);
                u.sec_vis[s].to(if (shown) 1 else 0, now);
            }
            card_top[s] = y + header_h;
            card_h[s] = body;
            u.sec_card[s] = card_top[s];
            if (shown) y += header_h + body + u.d(20);
        }
        // Each reminder's place.
        for (0..n) |i| {
            const s = @backingInt(u.rowSection(i, now, wall));
            const f = u.rowFx(i);
            const open = s != 2 or u.st.completed_open == 1;
            const visible = u.passesFilter(i) and open;
            const target = card_top[s] + @as(f32, @floatFromInt(counts[s])) * row_h;
            if (visible) counts[s] += 1;
            const dragging = if (u.drag) |dr| dr.slot == u.ids[i] else false;
            if (!f.placed) {
                f.y.set(target);
                f.placed = true;
                if (f.vis.target == 0 and visible) f.vis.to(1, now);
            } else if (!dragging) f.y.to(target, now);
            if (f.vis.target != @as(f32, if (visible) 1 else 0) and f.placed) f.vis.to(if (visible) 1 else 0, now);
        }

        // Draw: sections and their cards.
        for (0..3) |s| {
            const sv = std.math.clamp(u.sec_vis[s].get(now), 0, 1);
            if (sv < 0.01) continue;
            const sec: Section = @fromBackingInt(@intCast(s));
            u.op(b, sv);
            const top = y0 + u.sec_top[s].get(now);
            const ch = @max(u.sec_h[s].get(now), 0);
            // Header: name, a count badge; Completed also folds and has hold-to-clear.
            const hy = top + u.d(24);
            var hx = m + u.d(4);
            if (sec == .completed) {
                const rot = std.math.clamp(u.chev.get(now), -0.2, 1.2) * std.math.pi / 2.0;
                const ccx = hx + u.d(5);
                const ccy = hy - u.d(4);
                const ax = @cos(rot);
                const ay = @sin(rot);
                // A chevron pointing right when folded, down when open.
                const p0 = .{ ccx + (-u.d(2.5)) * ax - (-u.d(5)) * ay, ccy + (-u.d(2.5)) * ay + (-u.d(5)) * ax };
                const p1 = .{ ccx + u.d(2.5) * ax, ccy + u.d(2.5) * ay };
                const p2 = .{ ccx + (-u.d(2.5)) * ax - u.d(5) * ay, ccy + (-u.d(2.5)) * ay + u.d(5) * ax };
                b.line(p0[0], p0[1], p1[0], p1[1], u.d(2), pal.muted);
                b.line(p1[0], p1[1], p2[0], p2[1], u.d(2), pal.muted);
                hx += u.d(18);
            }
            const lw = t.draw(b, .caps, hx, hy, pal.muted, section_names[s]);
            var nb: [8]u8 = undefined;
            const ns = std.fmt.bufPrint(&nb, "{d}", .{totals[s]}) catch "";
            const bw = t.width(.tiny, ns) + u.d(14);
            const bx = hx + lw + u.d(8);
            b.rect(.{ bx, hy - u.d(14), bw, u.d(20) }, u.d(10), color.alpha(if (sec == .today) u.accent else pal.ink, if (sec == .today) 0.16 else 0.08), true);
            _ = t.draw(b, .tiny, bx + u.d(7), t.baselineFor(.tiny, hy - u.d(4)), if (sec == .today) color.mix(u.accent, pal.ink, 0.25) else pal.muted, ns);
            if (sec == .completed) {
                u.addHit(.{ m, top, bx + bw - m + u.d(16), header_h }, .section, 0);
                u.clearPill(b, t, now, top + u.d(4), m + cw);
            }
            if (ch > 0.5) {
                const r = u.d(22);
                if (u.dk < 0.98 and u.fk < 0.5)
                    b.shadowUnder(.{ m + u.d(4), top + header_h + u.d(6), cw - u.d(8), ch }, r, u.d(14), color.alpha(pal.shadow, 0.06 + 0.2 * u.dk), .{ m, top + header_h, cw, ch }, r);
                u.card(b, .{ m, top + header_h, cw, ch }, @splat(r), pal.surface);
                if (sec == .today and totals[s] == 0) {
                    const ey = top + header_h;
                    t.drawCentered(b, .body_med, u.w / 2, ey + u.d(33), pal.ink, if (u.st.filter_tag == 0) "Nothing due today" else "Nothing here today");
                    t.drawCentered(b, .small, u.w / 2, ey + u.d(55), pal.muted, "Tap + to add a reminder");
                }
            }
            u.op(b, 1);
        }

        // The deleted reminder, sliding away while the gap closes.
        if (u.ghost.active) {
            const gh = row_h * std.math.clamp(u.ghost.height.get(now), 0, 1);
            if (gh > 0.5) {
                const gy = y0 + u.ghost.y;
                const saved = b.clip;
                b.clip = .{ saved[0], @max(saved[1], gy), saved[2], @min(saved[3], gy + gh) };
                const off = u.ghost.slide.get(now);
                const k = std.math.clamp(1 + off / u.w, 0, 1);
                u.op(b, k);
                b.box(.{ m, gy, cw, row_h }, @splat(u.d(18)), color.mix(pal.surface, pal.danger, 0.85), clear, 0, true);
                _ = t.drawFit(b, .body, m + u.d(56) + off, t.baselineFor(.body, gy + row_h / 2), pal.on_accent, u.ghost.title[0..u.ghost.title_len], cw - u.d(80));
                u.op(b, 1);
                b.clip = saved;
            }
        }

        // Rows.
        var first_in: [3]bool = @splat(true);
        var shown: [3]usize = @splat(0);
        for (0..n) |i| {
            const slot = u.ids[i];
            const f = &u.rows[slot];
            const s = @backingInt(u.rowSection(i, now, wall));
            const vis = std.math.clamp(f.vis.get(now), 0, 1);
            const visible_target = f.vis.target > 0.5;
            if (visible_target) shown[s] += 1;
            const dragging = if (u.drag) |dr| dr.slot == slot else false;
            if (dragging) continue;
            if (u.menu.open and u.menu.slot == slot) {
                // It is drawn lifted, over the blur.
                u.row_rect[slot] = .{ m + u.base_dx, y0 + f.y.get(now), cw, row_h };
                if (visible_target) first_in[s] = false;
                continue;
            }
            if (vis < 0.01) continue;
            const ry = y0 + f.y.get(now);
            if (ry > u.h or ry + row_h < u.vp_top) {
                if (visible_target) first_in[s] = false;
                continue;
            }
            const is_first = first_in[s];
            const is_last = shown[s] == totals[s] and visible_target;
            const settled = @abs(f.y.get(now) - f.y.target) < u.d(2);
            const corners: [4]f32 = .{
                if (is_first) u.d(22) else 0, if (is_first) u.d(22) else 0,
                if (is_last) u.d(22) else 0,  if (is_last) u.d(22) else 0,
            };
            u.op(b, vis);
            if (!is_first and settled and vis > 0.99)
                b.rect(.{ m + u.d(56), ry, cw - u.d(72), @max(1, u.d(0.6)) }, 0, color.alpha(pal.faint, 0.5), false);
            u.taskRow(b, t, now, wall, i, m, ry, cw, row_h, corners, !settled, false);
            u.op(b, 1);
            if (visible_target) first_in[s] = false;
            if (vis > 0.6 and settled) {
                u.addHit(.{ m, ry, cw, row_h }, .row, @intCast(i));
                u.addHit(.{ m, ry, u.d(52), row_h }, .check, @intCast(i));
                if (u.st.tasks[i].done == 0) u.addHit(.{ m + cw - u.d(86), ry, u.d(48), row_h }, .play, @intCast(i));
                u.addHit(.{ m + cw - u.d(38), ry, u.d(38), row_h }, .grip, @intCast(i));
            }
        }

        // The dragged reminder: lifted, over everything, with the drop line where it lands.
        if (u.drag) |dr| if (u.indexOfSlot(dr.slot)) |i| {
            const f = &u.rows[dr.slot];
            const lift = std.math.clamp(f.lift.get(now), 0, 1.2);
            // Where it will land.
            const land = y0 + f.y.target;
            b.rect(.{ m, land, cw, row_h }, u.d(18), color.alpha(u.accent, 0.07), true);
            b.line(m + u.d(16), land + u.d(1), m + cw - u.d(16), land + u.d(1), u.d(2.5), u.accent);
            circle(b, m + u.d(12), land + u.d(1), u.d(4.5), u.accent);
            circle(b, m + u.d(12), land + u.d(1), u.d(2), pal.surface);
            const ry = dr.y - dr.grab;
            f.y.set(ry - y0);
            u.liftedRow(b, t, now, wall, i, m, ry, cw, row_h, lift);
        };

        y += u.d(4);
        _ = t.draw(b, .small, m + u.d(2), y0 + y + u.d(14), pal.muted, "Hold for options \u{00B7} swipe to finish or delete");
        y += u.d(26);
        return y + (u.h - u.nav_top) + u.d(20);
    }

    fn reorderStep(u: *Ui, dr: Drag, y0: f32, row_h: f32, now: u64, wall: i64) void {
        const i = u.indexOfSlot(dr.slot) orelse return;
        const s = dr.sec;
        // The visible reminders of its section, in order.
        var list: [max_tasks]usize = undefined;
        var n: usize = 0;
        var pos: usize = 0;
        for (0..u.st.task_count) |k| {
            if (u.rowSection(k, now, wall) != s or !u.passesFilter(k)) continue;
            if (s == .completed and u.st.completed_open == 0) continue;
            if (k == i) pos = n;
            list[n] = k;
            n += 1;
        }
        if (n < 2) return;
        const centre = dr.y - dr.grab + row_h / 2 - y0;
        const rel = (centre - u.sec_card[@backingInt(s)]) / row_h;
        const want: usize = @intFromFloat(std.math.clamp(@floor(rel), 0, @as(f32, @floatFromInt(n - 1))));
        if (want == pos) return;
        u.listMove(i, list[want]);
        u.syncRows(now);
        u.feel(.detent);
    }

    fn clearPill(u: *Ui, b: *Batch, t: *const Text, now: u64, y: f32, right: f32) void {
        const pal = &u.pal;
        const label = "Hold to clear";
        const pw = t.width(.tiny, label) + u.d(24);
        const ph = u.d(28);
        const x = right - pw;
        var fill = std.math.clamp(u.hold_fill[1].get(now), 0, 1);
        if (u.holding) |hd| if (hd.id == .clear_done and !hd.done) {
            fill = holdEase(@as(f32, @floatFromInt(now -| hd.t0)) / @as(f32, @floatFromInt(intent.hold_ns)));
        };
        b.scaleAbout(u.pressScale(.clear_done, 0, now, 0.05), x + pw / 2, y + ph / 2);
        b.box(.{ x, y, pw, ph }, @splat(ph / 2), color.alpha(pal.ink, 0.06), color.alpha(pal.faint, 0.7 * (1 - u.fk)), u.d(1), true);
        if (fill > 0.003) {
            const saved = b.clip;
            b.clip = .{ @max(saved[0], x), saved[1], @min(saved[2], x + pw * fill), saved[3] };
            b.rect(.{ x, y, pw, ph }, ph / 2, color.alpha(pal.danger, 0.9), true);
            b.clip = saved;
        }
        const ink = if (fill > 0.5) pal.on_accent else pal.muted;
        _ = t.draw(b, .tiny, x + u.d(12), t.baselineFor(.tiny, y + ph / 2), ink, label);
        u.reset(b);
        u.addHit(.{ x - u.d(6), y - u.d(8), pw + u.d(12), ph + u.d(16) }, .clear_done, 0);
    }

    /// One reminder: priority checkbox, title, due pill, list and pips, focus button and grip.
    fn taskRow(u: *Ui, b: *Batch, t: *const Text, now: u64, wall: i64, i: usize, x: f32, y: f32, w: f32, h: f32, corners: [4]f32, floating: bool, lifted: bool) void {
        const pal = &u.pal;
        const tk = &u.st.tasks[i];
        const slot = u.ids[i];
        const f = &u.rows[slot];
        const off = if (lifted) 0 else f.swipe.get(now);
        const cy = y + h / 2;
        const thresh = u.w * 0.28;
        u.row_rect[slot] = .{ x + u.base_dx, y, w, h };

        // What a swipe will do, revealed underneath.
        if (off > 0.5) {
            const k = std.math.clamp(off / thresh, 0, 1);
            const bgc = color.mix(pal.sunken, pal.accent[1], 0.35 + 0.65 * k);
            b.box(.{ x, y, off + u.d(26), h }, .{ corners[0], 0, 0, corners[3] }, bgc, clear, 0, true);
            const ix = x + u.d(30);
            const ink = color.mix(pal.muted, pal.on_accent, k);
            t.drawIconScaled(b, .check, ix, cy, 0.9 + 0.25 * k, ink);
            _ = t.draw(b, .label, ix + u.d(18), t.baselineFor(.label, cy), ink, if (tk.done == 1) "Reopen" else "Complete");
        } else if (off < -0.5) {
            const k = std.math.clamp(-off / thresh, 0, 1);
            const bgc = color.mix(pal.sunken, pal.danger, 0.35 + 0.65 * k);
            b.box(.{ x + w + off - u.d(26), y, -off + u.d(26), h }, .{ 0, corners[1], corners[2], 0 }, bgc, clear, 0, true);
            const ink = color.mix(pal.muted, if (u.dk > 0.5) pal.inverse_ink else pal.on_accent, k);
            const lw = t.width(.label, "Delete");
            const lx = x + w - u.d(22) - lw;
            _ = t.draw(b, .label, lx, t.baselineFor(.label, cy), ink, "Delete");
            t.drawIcon(b, .trash, lx - u.d(18), cy, ink);
        }

        // Pressing in toward the long press (after a short delay, so taps never flash).
        var press: f32 = 0;
        if (u.gesture) |g| if (g.kind == .pending and g.hit.id == .row and g.slot == slot and !g.caught) {
            const el = now -| g.t0;
            if (el > intent.press_delay_ns) press = std.math.clamp(@as(f32, @floatFromInt(el - intent.press_delay_ns)) / @as(f32, @floatFromInt(intent.long_press_ns - intent.press_delay_ns)), 0, 1);
        };
        b.dx = u.base_dx + off;
        if (press > 0) b.scaleAbout(1 - 0.035 * press, x + w / 2, cy);
        const now_k = std.math.clamp(f.now_t.get(now), 0, 1);
        if (@abs(off) > 0.5 or now_k > 0.01 or floating or press > 0) {
            const base = color.mix(pal.surface, color.mix(pal.surface, u.accent, 0.1), now_k);
            const sr = if (floating or press > 0) u.d(18) else u.d(16) * std.math.clamp(@abs(off) / u.d(24), 0, 1);
            const rr: [4]f32 = .{ @max(corners[0], sr), @max(corners[1], sr), @max(corners[2], sr), @max(corners[3], sr) };
            if (floating and !lifted) b.shadow(.{ x + u.d(4), y + u.d(4), w - u.d(8), h }, u.d(18), u.d(8), color.alpha(pal.shadow, 0.12 + 0.2 * u.dk));
            if (u.fk > 0.002 and @abs(off) < 0.5 and !floating and press == 0) {
                // On glass, the "now" tint is a wash over the pane.
                b.box(.{ x, y, w, h }, rr, color.alpha(u.accent, 0.13 * now_k), clear, 0, true);
            } else {
                u.card(b, .{ x, y, w, h }, rr, base);
                if (u.fk > 0.002) b.box(.{ x, y, w, h }, rr, color.alpha(u.accent, 0.13 * now_k), clear, 0, true);
            }
            if (press > 0) b.box(.{ x, y, w, h }, rr, color.alpha(pal.ink, 0.05 * press), clear, 0, true);
        }
        if (now_k > 0.01) b.rect(.{ x + u.d(4), y + u.d(18), u.d(3.5) * now_k, h - u.d(36) }, u.d(2), u.accent, false);

        // Priority checkbox.
        const dk = std.math.clamp(f.done_t.get(now), -0.1, 1.25);
        const dkc = std.math.clamp(dk, 0, 1);
        const ccx = x + u.d(30);
        const ccy = y + u.d(25);
        const cr = u.d(11);
        const pk = u.prioColor(tk.priority);
        const ring_k = if (tk.priority == .none) color.mix(pal.faint, pal.muted, 0.4) else pk;
        const cs = (1 - 0.15 * u.pressK(.{ .id = .check, .idx = @intCast(i) }, now)) * (1 + 0.12 * @max(dk - dkc, 0) * 4);
        b.box(.{ ccx - cr * cs, ccy - cr * cs, cr * 2 * cs, cr * 2 * cs }, @splat(cr * cs), color.alpha(if (tk.priority == .none) pal.muted else pk, dkc), color.alpha(ring_k, 1), u.d(2), false);
        if (tk.priority != .none and dkc < 0.99) b.box(.{ ccx - cr, ccy - cr, cr * 2, cr * 2 }, @splat(cr), color.alpha(pk, 0.1 * (1 - dkc)), clear, 0, false);
        if (dkc > 0.02) {
            const saved = b.opacity;
            b.opacity = saved * dkc;
            t.drawIconScaled(b, .check, ccx, ccy, 0.72 + 0.34 * dk, pal.on_accent);
            b.opacity = saved;
        }

        // Title, struck through as it gets done.
        const tx = x + u.d(56);
        const room = w - u.d(56) - u.d(96);
        const ink = color.mix(pal.ink, pal.muted, dkc);
        const base_y = y + u.d(31);
        const tw = t.drawFit(b, if (now_k > 0.5) .body_med else .body, tx, base_y, ink, tk.name(), room);
        if (dkc > 0.01) b.rect(.{ tx, base_y - u.d(5), tw * dkc, @max(1.5, u.d(1.3)) }, u.d(0.7), color.alpha(pal.muted, 0.9), false);

        // Second line: due pill, list, sessions.
        var mx = tx;
        const my = y + u.d(51);
        var db: [32]u8 = undefined;
        const due = intent.dueLabel(&db, tk.due_ms, wall, u.tz);
        {
            const pill_bg: Color, const pill_ink: Color = if (tk.done == 1)
                .{ color.alpha(pal.ink, 0.05), pal.muted }
            else switch (due.kind) {
                .overdue => .{ color.alpha(pal.danger, 0.14), color.mix(pal.danger, pal.ink, 0.15) },
                .soon => .{ color.alpha(u.accent, 0.14), color.mix(u.accent, pal.ink, 0.2) },
                .today => .{ color.alpha(pal.ink, 0.07), pal.ink },
                .later => .{ color.alpha(pal.ink, 0.05), pal.muted },
                .anytime => .{ clear, pal.muted },
            };
            const pw = t.width(.tiny, due.text);
            if (due.kind != .anytime or tk.done == 1) {
                b.rect(.{ mx - u.d(1), my - u.d(10.5), pw + u.d(27), u.d(21) }, u.d(10.5), pill_bg, true);
                t.drawIcon(b, .mini_clock, mx + u.d(9), my, pill_ink);
                _ = t.draw(b, .tiny, mx + u.d(18), t.baselineFor(.tiny, my) - u.d(0.4), pill_ink, due.text);
                mx += pw + u.d(34);
            } else {
                _ = t.draw(b, .tiny, mx, t.baselineFor(.tiny, my) - u.d(0.4), pill_ink, due.text);
                mx += pw + u.d(12);
            }
        }
        circle(b, mx + u.d(3), my, u.d(3.2), u.tagColor(tk.tag));
        const tag_w = t.draw(b, .tiny, mx + u.d(10), t.baselineFor(.tiny, my), pal.muted, tag_names[@backingInt(tk.tag)]);
        mx += tag_w + u.d(20);
        if (tk.est > 0 and mx + u.d(40) < x + w - u.d(96)) {
            for (0..tk.est) |k| {
                const pxk = mx + @as(f32, @floatFromInt(k)) * u.d(9);
                if (k < tk.sessions) circle(b, pxk, my, u.d(3), u.accent) else ring(b, pxk, my, u.d(3), u.d(1.1), pal.faint);
            }
        }

        // Focus on it now (not once it is done: it fades out as the row is checked).
        const px = x + w - u.d(62);
        const is_current = u.st.current == @as(i8, @intCast(i));
        const ps = 1 - 0.1 * u.pressK(.{ .id = .play, .idx = @intCast(i) }, now);
        const pr = u.d(17) * ps;
        const live = 1 - std.math.clamp(f.done_t.get(now), 0, 1);
        if (live > 0.01) {
            const saved = b.opacity;
            b.opacity = saved * live;
            circle(b, px, cy, pr, if (is_current) u.accent else color.alpha(pal.ink, 0.07));
            t.drawIconScaled(b, .play, px, cy, 0.88 * ps, if (is_current) pal.on_accent else pal.ink);
            b.opacity = saved;
        }

        // Optically balanced 2×3 grip dots.
        const gx = x + w - u.d(22);
        t.drawIcon(b, .grip, gx, cy, color.alpha(pal.muted, 0.72));
        u.reset(b);
    }

    fn liftedRow(u: *Ui, b: *Batch, t: *const Text, now: u64, wall: i64, i: usize, x: f32, y: f32, w: f32, h: f32, lift: f32) void {
        const pal = &u.pal;
        const sc = 1 + 0.03 * lift;
        b.scaleAbout(sc, x + w / 2, y + h / 2);
        // Under the opaque card: only the bands around it are shaded.
        const cover: [4]f32 = .{ x, y, w, h };
        b.shadowUnder(.{ x + u.d(6), y + u.d(12), w - u.d(12), h }, u.d(18), u.d(18), color.alpha(pal.shadow, (0.22 + 0.25 * u.dk) * std.math.clamp(lift, 0, 1)), cover, u.d(18));
        b.shadowUnder(.{ x + u.d(2), y + u.d(3), w - u.d(4), h }, u.d(18), u.d(4), color.alpha(pal.shadow, 0.1 * std.math.clamp(lift, 0, 1)), cover, u.d(18));
        const saved_dx = u.base_dx;
        u.base_dx = b.dx;
        // An opaque card under it, so it reads above the backdrop in every theme.
        const base = color.mix(pal.surface, pal.bg, 0.0);
        b.rect(.{ x, y, w, h }, u.d(18), if (u.fk > 0.002) color.mix(base, pal.inverse, 0.08) else base, true);
        u.taskRow(b, t, now, wall, i, x, y, w, h, @splat(u.d(18)), true, true);
        u.base_dx = saved_dx;
        b.scaleAbout(sc, x + w / 2, y + h / 2);
        b.box(.{ x, y, w, h }, @splat(u.d(18)), clear, color.alpha(color.mix(pal.faint, pal.glass_rim, u.fk), 0.7), u.d(1), true);
        u.reset(b);
    }

    // ---------------------------------------------------------------------------------------
    // Floating layers

    fn navBar(u: *Ui, b: *Batch, t: *const Text, now: u64, wall: i64, tab_k: f32) void {
        const pal = &u.pal;
        const nh = u.d(60);
        const pw = u.d(236);
        const fab = u.d(60);
        const gap = u.d(12);
        const fk_fab = std.math.clamp(u.fab_t.get(now), -0.1, 1.3);
        const fab_on = std.math.clamp(fk_fab, 0, 1);
        const cx_focus = (u.w - pw) / 2;
        const cx_tasks = (u.w - (pw + gap + fab)) / 2;
        const px = cx_focus + (cx_tasks - cx_focus) * fab_on;
        const py = u.nav_top;
        b.shadowUnder(.{ px + u.d(8), py + u.d(10), pw - u.d(16), nh }, nh / 2, u.d(16), color.alpha(pal.shadow, 0.16 + 0.22 * u.dk), .{ px, py, pw, nh }, nh / 2);
        u.pane(b, .{ px, py, pw, nh }, nh / 2);
        // The active tab's capsule slides across.
        const seg = (pw - u.d(10)) / 2;
        const k = std.math.clamp(tab_k, -0.05, 1.05);
        const hx = px + u.d(5) + k * seg;
        b.rect(.{ hx, py + u.d(5), seg, nh - u.d(10) }, (nh - u.d(10)) / 2, color.alpha(pal.ink, 0.09 + 0.03 * u.fk), true);
        inline for (.{ Hit.nav_focus, Hit.nav_tasks }, 0..) |id, i| {
            const fi: f32 = @floatFromInt(i);
            const sx = px + u.d(5) + fi * seg;
            const mid = sx + seg / 2;
            const on = 1 - std.math.clamp(@abs(k - fi), 0, 1);
            const ink = color.mix(pal.muted, pal.ink, on);
            const ic = color.mix(pal.muted, u.accent, on);
            b.scaleAbout(u.pressScale(id, 0, now, 0.07), mid, py + nh / 2);
            var lb: [16]u8 = undefined;
            const label: []const u8 = if (i == 0)
                (if (u.st.run != .idle) clockText(&lb, u.st.remainingMs(wall)) else "Focus")
            else
                "Tasks";
            const style: Style = if (i == 0 and u.st.run != .idle) .button else .label;
            const lw = t.width(style, label);
            var badge_w: f32 = 0;
            var nb: [8]u8 = undefined;
            const active = u.st.activeCount();
            const ns = std.fmt.bufPrint(&nb, "{d}", .{active}) catch "";
            if (i == 1 and active > 0) badge_w = @max(t.width(.tiny, ns) + u.d(10), u.d(20)) + u.d(6);
            const total = u.d(19) + u.d(7) + lw + badge_w;
            const x0 = mid - total / 2;
            const icy = py + nh / 2;
            t.drawIcon(b, if (i == 0) .clock else .tasks, x0 + u.d(9.5), icy, ic);
            _ = t.draw(b, style, x0 + u.d(26), t.baselineFor(style, icy), ink, label);
            if (badge_w > 0) {
                const bx = x0 + u.d(26) + lw + u.d(6);
                const bw = badge_w - u.d(6);
                b.rect(.{ bx, icy - u.d(10), bw, u.d(20) }, u.d(10), u.accent, true);
                t.drawCentered(b, .tiny, bx + bw / 2, t.baselineFor(.tiny, icy) - u.d(0.4), pal.on_accent, ns);
            }
            b.resetTransform();
            u.addHit(.{ sx, py, seg, nh }, id, 0);
        }

        // The add button, on the Tasks tab.
        if (fab_on > 0.01) {
            const fx0 = px + pw + gap;
            const fcy = py + nh / 2;
            const s = @max(fk_fab, 0) * (1 - 0.08 * u.pressK(.{ .id = .fab }, now));
            b.opacity = fab_on;
            b.scaleAbout(s, fx0 + fab / 2, fcy);
            b.shadowUnder(.{ fx0 + u.d(6), py + u.d(10), fab - u.d(12), fab }, fab / 2, u.d(14), color.alpha(u.accent, 0.35 * (1 - 0.5 * u.dk)), .{ fx0, py, fab, fab }, fab / 2);
            b.rect(.{ fx0, py, fab, fab }, fab / 2, u.accent, true);
            t.drawIcon(b, .plus, fx0 + fab / 2, fcy, pal.on_accent);
            b.resetTransform();
            b.opacity = 1;
            if (u.st.tab == .tasks) u.addHit(.{ fx0 - u.d(4), py - u.d(4), fab + u.d(8), fab + u.d(8) }, .fab, 0);
        }
    }

    fn toastLayer(u: *Ui, b: *Batch, t: *const Text, now: u64) void {
        const show = u.toast.show.get(now);
        if (show < 0.002 and u.toast.show.target == 0) return;
        const pal = &u.pal;
        const m = u.d(16);
        const th = u.d(54);
        const y = u.nav_top - u.d(12) - th + (1 - show) * u.d(40);
        b.opacity = std.math.clamp(show * 1.5, 0, 1);
        b.shadowUnder(.{ m + u.d(6), y + u.d(10), u.w - 2 * m - u.d(12), th }, th / 2, u.d(16), color.alpha(pal.shadow, 0.3), .{ m, y, u.w - 2 * m, th }, th / 2);
        b.rect(.{ m, y, u.w - 2 * m, th }, th / 2, pal.inverse, true);
        const undo_w: f32 = if (u.toast.undo) u.d(84) else 0;
        _ = t.drawFit(b, .body, m + u.d(22), t.baselineFor(.body, y + th / 2), pal.inverse_ink, u.toast.msg[0..u.toast.len], u.w - 2 * m - u.d(40) - undo_w);
        u.addHit(.{ m, y, u.w - 2 * m, th }, .toast, 0);
        if (u.toast.undo) {
            const opp = theme.mix(&theme.dark, &theme.light, u.dk);
            const k = u.mixAccent(&opp, now);
            const ux = u.w - m - undo_w;
            const p = u.pressK(.{ .id = .undo }, now);
            if (p > 0.001) b.rect(.{ ux + u.d(6), y + u.d(8), undo_w - u.d(14), th - u.d(16) }, (th - u.d(16)) / 2, color.alpha(pal.inverse_ink, 0.12 * p), true);
            t.drawCentered(b, .button, ux + undo_w / 2 - u.d(4), t.baselineFor(.button, y + th / 2), k, "Undo");
            u.addHit(.{ ux, y, undo_w, th }, .undo, 0);
        }
        b.opacity = 1;
    }

    fn bannerLayer(u: *Ui, b: *Batch, t: *const Text, now: u64, wall: i64) void {
        const show = u.banner.t.get(now);
        if (show < 0.002 and !u.banner.active) return;
        const i = u.indexOfSlot(u.banner.slot) orelse return;
        const tk = &u.st.tasks[i];
        const pal = &u.pal;
        const m = u.d(12);
        const bh = u.d(124);
        const bw = u.w - 2 * m;
        const y = u.top + u.d(6) - (1 - show) * (bh + u.top + u.d(12));
        b.opacity = std.math.clamp(show * 1.4, 0, 1);
        b.shadowUnder(.{ m + u.d(8), y + u.d(12), bw - u.d(16), bh }, u.d(28), u.d(20), color.alpha(pal.shadow, 0.28 + 0.2 * u.dk), .{ m, y, bw, bh }, u.d(28));
        u.pane(b, .{ m, y, bw, bh }, u.d(28));
        u.addHit(.{ m, y, bw, bh }, .banner, 0);
        // Bell.
        const ix = m + u.d(34);
        const iy = y + u.d(36);
        circle(b, ix, iy, u.d(18), u.accent);
        t.drawIcon(b, .bell, ix, iy, pal.on_accent);
        const tx = ix + u.d(30);
        var db: [32]u8 = undefined;
        const due = intent.dueLabel(&db, tk.due_ms, wall + 1, u.tz);
        var hb: [48]u8 = undefined;
        const head = std.fmt.bufPrint(&hb, "REMINDER \u{00B7} {s}", .{if (due.kind == .overdue) "NOW" else "SOON"}) catch "REMINDER";
        _ = t.draw(b, .caps, tx, y + u.d(29), u.accent, head);
        _ = t.drawFit(b, .body_med, tx, y + u.d(52), pal.ink, tk.name(), bw - (tx - m) - u.d(18));
        // Actions.
        const by = y + bh - u.d(52);
        const bhh = u.d(38);
        const done_w = u.d(96);
        const snooze_w = u.d(96);
        const dx0 = m + bw - u.d(14) - done_w;
        const sx0 = dx0 - u.d(10) - snooze_w;
        b.scaleAbout(u.pressScale(.banner_snooze, 0, now, 0.06), sx0 + snooze_w / 2, by + bhh / 2);
        b.box(.{ sx0, by, snooze_w, bhh }, @splat(bhh / 2), color.alpha(pal.ink, 0.08), clear, 0, true);
        t.drawCentered(b, .label, sx0 + snooze_w / 2, t.baselineFor(.label, by + bhh / 2), pal.ink, "+15 min");
        b.resetTransform();
        b.scaleAbout(u.pressScale(.banner_done, 0, now, 0.06), dx0 + done_w / 2, by + bhh / 2);
        b.rect(.{ dx0, by, done_w, bhh }, bhh / 2, u.accent, true);
        t.drawCentered(b, .label, dx0 + done_w / 2, t.baselineFor(.label, by + bhh / 2), pal.on_accent, "Done");
        b.resetTransform();
        u.addHit(.{ sx0, by - u.d(4), snooze_w, bhh + u.d(8) }, .banner_snooze, 0);
        u.addHit(.{ dx0, by - u.d(4), done_w, bhh + u.d(8) }, .banner_done, 0);
        b.opacity = 1;
    }

    fn perfPanel(u: *Ui, b: *Batch, t: *const Text, perf: *const Perf, now: u64) void {
        const pal = &u.pal;
        const k = std.math.clamp(u.panel.get(now), 0, 1.2);
        const pw = @min(u.w - u.d(32), u.d(318));
        const ph = u.d(236);
        const x = u.w - u.d(16) - pw;
        const y = u.top + u.d(56);
        b.opacity = std.math.clamp(k, 0, 1);
        b.scaleAbout(0.92 + 0.08 * k, x + pw - u.d(40), y);
        b.shadowUnder(.{ x + u.d(6), y + u.d(10), pw - u.d(12), ph }, u.d(24), u.d(14), color.alpha(pal.shadow, 0.3 + 0.15 * u.dk), .{ x, y, pw, ph }, u.d(24));
        u.pane(b, .{ x, y, pw, ph }, u.d(24));
        const ink = pal.ink;
        const dim = pal.muted;
        const px = x + u.d(18);
        _ = t.draw(b, .caps, px, y + u.d(28), dim, "FRAME PERFORMANCE");

        // Hold: draw every frame at the display's own rate to see the steady-state cost.
        const sw_w = u.d(40);
        const sw_h = u.d(24);
        const sx = x + pw - u.d(18) - sw_w;
        const sy = y + u.d(14);
        const hk = std.math.clamp(u.hold_knob.get(now), -0.1, 1.1);
        const on_col = color.mix(color.alpha(ink, 0.2), u.accent, std.math.clamp(hk, 0, 1));
        b.rect(.{ sx, sy, sw_w, sw_h }, sw_h / 2, on_col, true);
        const kx = sx + u.d(3) + hk * (sw_w - sw_h);
        circle(b, kx + (sw_h - u.d(6)) / 2, sy + sw_h / 2, (sw_h - u.d(6)) / 2, color.mix(pal.surface, pal.inverse_ink, u.dk * 0.0));
        var hzb: [24]u8 = undefined;
        const hz_label = std.fmt.bufPrint(&hzb, "Hold {d:.0} Hz", .{u.target_hz}) catch "Hold";
        _ = t.draw(b, .tiny, sx - u.d(8) - t.width(.tiny, hz_label), t.baselineFor(.tiny, sy + sw_h / 2), dim, hz_label);
        u.addHit(.{ x, y, pw, ph }, .panel, 0);
        u.addHit(.{ sx - u.d(84), sy - u.d(12), sw_w + u.d(96), sw_h + u.d(24) }, .hold_hz, 0);

        const fps = perf.fps(now);
        const cpu = perf.stats(false, 90);
        const gpu_s = perf.stats(true, 90);
        var buf: [48]u8 = undefined;
        const col_w = (pw - u.d(36)) / 3;
        const rows_y = y + u.d(78);
        const fps_s = if (fps < 1) "idle" else std.fmt.bufPrint(&buf, "{d:.0}", .{fps}) catch "";
        _ = t.draw(b, .stat, px - u.d(1), rows_y, ink, fps_s);
        _ = t.draw(b, .tiny, px, rows_y + u.d(18), dim, if (fps < 1) "0% at rest" else "frames / s");
        var b2: [32]u8 = undefined;
        _ = t.draw(b, .body_med, px + col_w, rows_y - u.d(10), ink, std.fmt.bufPrint(&b2, "{d:.2} ms", .{cpu.median / 1000}) catch "");
        var b3: [32]u8 = undefined;
        _ = t.draw(b, .tiny, px + col_w, rows_y + u.d(8), dim, std.fmt.bufPrint(&b3, "CPU p95 {d:.2}", .{cpu.p95 / 1000}) catch "");
        var b4: [32]u8 = undefined;
        _ = t.draw(b, .body_med, px + col_w * 2, rows_y - u.d(10), ink, if (gpu_s.n == 0) "n/a" else std.fmt.bufPrint(&b4, "{d:.2} ms", .{gpu_s.median / 1000}) catch "");
        var b5: [32]u8 = undefined;
        _ = t.draw(b, .tiny, px + col_w * 2, rows_y + u.d(8), dim, if (gpu_s.n == 0) "GPU timer" else std.fmt.bufPrint(&b5, "GPU p95 {d:.2}", .{gpu_s.p95 / 1000}) catch "");

        // The last 90 frames: GPU time (or CPU without a timer) against the frame budget.
        const gx = px;
        const gy = y + u.d(110);
        const gw = pw - u.d(36);
        const gh = u.d(70);
        b.rect(.{ gx, gy, gw, gh }, u.d(10), color.alpha(ink, 0.06), true);
        const budget_us = 1e6 / @max(u.target_hz, 30);
        const scale_us = budget_us * 1.25;
        const bottom = gy + gh - u.d(6);
        const top_y = gy + u.d(8);
        const budget_y = bottom - (budget_us / scale_us) * (bottom - top_y);
        var lb: [24]u8 = undefined;
        const blabel = std.fmt.bufPrint(&lb, "{d:.1} ms budget", .{budget_us / 1000}) catch "";
        const blw = t.width(.tiny, blabel);
        b.rect(.{ gx + u.d(6), budget_y, gw - blw - u.d(20), @max(1, u.d(1)) }, 0, color.alpha(ink, 0.25), false);
        _ = t.draw(b, .tiny, gx + gw - blw - u.d(8), budget_y + u.d(4), dim, blabel);
        const bars = 90;
        const bw = gw / @as(f32, bars);
        const use_gpu = gpu_s.n > 0;
        for (0..bars) |i| {
            const v = if (use_gpu) perf.recentGpu(bars - 1 - i) else perf.recentCpu(bars - 1 - i);
            if (v <= 0) continue;
            const hh = @max(@min(v / scale_us, 1) * (bottom - top_y), u.d(1.5));
            b.rect(.{ gx + @as(f32, @floatFromInt(i)) * bw + bw * 0.18, bottom - hh, bw * 0.64, hh }, bw * 0.3, if (v > budget_us) pal.danger else color.alpha(u.accent, 0.9), false);
        }
        var b6: [96]u8 = undefined;
        const foot = std.fmt.bufPrint(&b6, "{s} \u{00B7} {d} draws \u{00B7} {d} inst \u{00B7} {d} allocs", .{ if (use_gpu) "GPU bars" else "CPU bars", perf.draw_calls, perf.instances, perf.frame_allocs }) catch "";
        _ = t.drawFit(b, .tiny, px, y + ph - u.d(22), dim, foot, pw - u.d(36));
        b.opacity = 1;
        b.resetTransform();
    }

    fn menuLayer(u: *Ui, b: *Batch, t: *const Text, now: u64, wall: i64) void {
        const pal = &u.pal;
        const k = std.math.clamp(u.menu.t.get(now), 0, 1.2);
        const kc = std.math.clamp(k, 0, 1);
        // The backdrop: blurred and dimmed. It reaches full strength early in the motion
        // (a quick dim, then the menu settles), which is also when the screen stops drawing
        // what it hides.
        const scrim_k = std.math.clamp(k * 1.6, 0, 1);
        b.opacity = scrim_k;
        const scrim_at = b.len;
        b.scrim(.{ 0, 0, u.w, u.h }, color.alpha(pal.shadow, 0.18 + 0.2 * u.dk), null);
        // At full strength the scrim hides everything under it: the screen skips drawing it.
        if (scrim_k >= 1) b.hidden = scrim_at;
        if (u.menu.open) u.addHit(.{ 0, 0, u.w, u.h }, .menu_scrim, 0);
        b.opacity = 1;
        // The reminder, lifted out of it.
        if (u.indexOfSlot(u.menu.slot)) |i| {
            const r = u.menu.anchor;
            b.opacity = kc;
            u.liftedRow(b, t, now, wall, i, r[0], r[1], r[2], r[3], kc);
            b.opacity = 1;
        }
        // The menu blooms from the row's edge.
        const mw = u.menuWidth();
        const mh = u.menuHeight();
        const ax = u.menu.x + u.d(24);
        const ay = if (u.menu.below) u.menu.y else u.menu.y + mh;
        b.opacity = std.math.clamp(k * 1.6, 0, 1);
        b.scaleAbout(0.6 + 0.4 * k, ax, ay);
        b.shadowUnder(.{ u.menu.x + u.d(8), u.menu.y + u.d(16), mw - u.d(16), mh }, u.d(26), u.d(24), color.alpha(pal.shadow, 0.3 + 0.2 * u.dk), .{ u.menu.x, u.menu.y, mw, mh }, u.d(26));
        u.pane(b, .{ u.menu.x, u.menu.y, mw, mh }, u.d(26));
        const ih = u.d(52);
        const iy0 = u.menu.y + u.d(6);
        // The highlight glides between items.
        const ha = std.math.clamp(u.menu.hl_a.get(now), 0, 1);
        if (ha > 0.01) {
            const hy = iy0 + u.menu.hl.get(now) * ih;
            b.rect(.{ u.menu.x + u.d(6), hy + u.d(2), mw - u.d(12), ih - u.d(4) }, u.d(16), color.alpha(pal.ink, 0.1 * ha), true);
        }
        for (menu_items, 0..) |label, j| {
            const iy = iy0 + @as(f32, @floatFromInt(j)) * ih;
            const danger = j == menu_items.len - 1;
            const ink = if (danger) pal.danger else pal.ink;
            if (j > 0) b.rect(.{ u.menu.x + u.d(18), iy, mw - u.d(36), @max(1, u.d(0.6)) }, 0, color.alpha(pal.faint, 0.6), false);
            _ = t.draw(b, .body, u.menu.x + u.d(20), t.baselineFor(.body, iy + ih / 2), ink, label);
            u.menuIcon(b, t, j, u.menu.x + mw - u.d(30), iy + ih / 2, ink);
            if (u.menu.open) u.addHit(.{ u.menu.x, iy, mw, ih }, .menu_item, @intCast(j));
        }
        b.opacity = 1;
        b.resetTransform();
    }

    fn menuIcon(_: *const Ui, b: *Batch, t: *const Text, j: usize, cx: f32, cy: f32, k: Color) void {
        const icon: text_mod.IconId = switch (j) {
            0 => .play,
            1 => .clock,
            2 => .arrow_right,
            3 => .flag,
            else => .trash,
        };
        t.drawIcon(b, icon, cx, cy, k);
    }

    fn sheetLayer(u: *Ui, b: *Batch, t: *const Text, now: u64) void {
        const pal = &u.pal;
        const k = std.math.clamp(u.sheet_t.get(now), 0, 1.15);
        const m = u.d(10);
        const sw = u.w - 2 * m;
        const pad = u.d(20);
        const sh = u.d(438);
        const floor_y = u.h - @max(u.ime + u.d(10), u.bottom + u.d(10));
        const y = floor_y - sh + (1 - k) * (sh + u.d(60));
        const sheet_a = std.math.clamp(k * 2, 0, 1);

        // The scrim, with no pixels under the sheet once the sheet is opaque (its straight
        // sided middle, a pixel in from its anti-aliased sides). Full strength early, as the menu's.
        const scrim_k = std.math.clamp(k * 1.6, 0, 1);
        b.opacity = scrim_k;
        const scrim_at = b.len;
        const reach = u.d(32) * 1.5287 + 1;
        const hole: ?[4]f32 = if (sheet_a >= 1) .{ m + 1, y + reach, m + sw - 1, y + sh - reach } else null;
        b.scrim(.{ 0, 0, u.w, u.h }, color.alpha(pal.shadow, 0.16 + 0.2 * u.dk), hole);
        // At full strength the scrim hides everything under it: the screen skips drawing it.
        if (scrim_k >= 1) b.hidden = scrim_at;
        b.opacity = 1;
        if (u.sheet_open) u.addHit(.{ 0, 0, u.w, u.h }, .sheet_scrim, 0);

        b.opacity = sheet_a;
        b.shadowUnder(.{ m + u.d(8), y + u.d(14), sw - u.d(16), sh }, u.d(32), u.d(26), color.alpha(pal.shadow, 0.3 + 0.2 * u.dk), .{ m, y, sw, sh }, u.d(32));
        u.pane(b, .{ m, y, sw, sh }, u.d(32));
        if (u.sheet_open) u.addHit(.{ m, y, sw, sh }, .sheet, 0);
        const x0 = m + pad;
        const inner = sw - 2 * pad;
        var cy = y + pad;

        // Title and close.
        _ = t.draw(b, .headline, x0, cy + u.d(24), pal.ink, "New reminder");
        {
            const bx = m + sw - pad - u.d(18);
            const by = cy + u.d(16);
            const s = u.pressScale(.sheet_close, 0, now, 0.1);
            b.scaleAbout(s, bx, by);
            circle(b, bx, by, u.d(17), color.alpha(pal.ink, 0.08));
            t.drawIcon(b, .close, bx, by, pal.muted);
            b.resetTransform();
            if (u.sheet_open) u.addHit(.{ bx - u.d(24), by - u.d(24), u.d(48), u.d(48) }, .sheet_close, 0);
        }
        cy += u.d(46);

        // The field, with a blinking caret.
        {
            const fh = u.d(54);
            b.box(.{ x0, cy, inner, fh }, @splat(u.d(16)), color.alpha(pal.ink, 0.06), color.alpha(u.accent, 0.8), u.d(1.5), true);
            const by = t.baselineFor(.body, cy + fh / 2);
            const fx0 = x0 + u.d(16);
            var caret_x = fx0;
            if (u.field_len == 0) {
                _ = t.draw(b, .body, fx0 + u.d(6), by, pal.muted, "What should Tempo remind you of?");
            } else {
                const s = u.field[0..u.field_len];
                // Keep the end in view.
                var start: usize = 0;
                while (start < s.len and t.width(.body, s[start..]) > inner - u.d(36)) start += 1;
                caret_x = fx0 + t.draw(b, .body, fx0, by, pal.ink, s[start..]);
            }
            const blink = ((now -| u.caret_t0) / (530 * ms)) % 2 == 0;
            if (blink and u.sheet_open) b.rect(.{ caret_x + u.d(1), cy + u.d(15), u.d(2), fh - u.d(30) }, u.d(1), u.accent, false);
            if (u.sheet_open) u.addHit(.{ x0, cy, inner, fh }, .field, 0);
            cy += fh + u.d(14);
        }

        // Quick fills, wrapping.
        {
            var x = x0;
            for (quick_fills, 0..) |q, i| {
                const qw = t.width(.label, q) + u.d(28);
                if (x + qw > x0 + inner) {
                    x = x0;
                    cy += u.d(44);
                }
                _ = u.chip(b, t, x, cy, q, null, 0, .quick_fill, @intCast(i), now);
                x += qw + u.d(8);
            }
            cy += u.d(36) + u.d(16);
        }
        // When.
        {
            var x = x0;
            for (due_chips, 0..) |q, i| {
                x += u.chip(b, t, x, cy, q, null, if (u.due_pick == i) 1 else 0, .due_chip, @intCast(i), now) + u.d(6);
            }
            cy += u.d(36) + u.d(10);
        }
        // Priority.
        {
            var x = x0;
            for (prio_names, 0..) |q, i| {
                const p: Priority = @fromBackingInt(@intCast(i));
                x += u.chip(b, t, x, cy, q, u.prioColor(p), if (u.prio_pick == p) 1 else 0, .prio_chip, @intCast(i), now) + u.d(6);
            }
            cy += u.d(36) + u.d(10);
        }
        // List.
        {
            var x = x0;
            for (tag_names, 0..) |q, i| {
                const tg: Tag = @fromBackingInt(@intCast(i));
                x += u.chip(b, t, x, cy, q, u.tagColor(tg), if (u.tag_pick == tg) 1 else 0, .tag_chip, @intCast(i), now) + u.d(6);
            }
            cy += u.d(36) + u.d(18);
        }
        // Add.
        {
            const bh = u.d(54);
            const ok = std.mem.trim(u8, u.field[0..u.field_len], " ").len > 0;
            b.scaleAbout(u.pressScale(.add, 0, now, 0.04), x0 + inner / 2, cy + bh / 2);
            b.rect(.{ x0, cy, inner, bh }, bh / 2, if (ok) u.accent else color.alpha(pal.ink, 0.12), true);
            t.drawCentered(b, .button, x0 + inner / 2, t.baselineFor(.button, cy + bh / 2), if (ok) pal.on_accent else pal.muted, "Add reminder");
            b.resetTransform();
            if (u.sheet_open) u.addHit(.{ x0, cy, inner, bh }, .add, 0);
        }
        b.opacity = 1;
    }
};

fn holdEase(p: f32) f32 {
    const x = std.math.clamp(p, 0, 1);
    // Starts gently, so a tap barely shows; ends steadily.
    return x * x * (3 - 2 * x) * 0.5 + x * 0.5;
}

fn modeName(m: Mode) []const u8 {
    return switch (m) {
        .focus => "Focus",
        .short => "Break",
        .long => "Long break",
    };
}

fn shortName(m: Mode) []const u8 {
    return switch (m) {
        .focus => "focus",
        .short => "short break",
        .long => "long break",
    };
}

fn clip(buf: []u8, s: []const u8, most: usize) []const u8 {
    if (s.len <= most) return s;
    var end = most;
    while (end > 0 and (s[end] & 0xC0) == 0x80) end -= 1;
    const cut = std.mem.trimEnd(u8, s[0..end], " ");
    @memcpy(buf[0..cut.len], cut);
    const ell = "\u{2026}";
    @memcpy(buf[cut.len..][0..ell.len], ell);
    return buf[0 .. cut.len + ell.len];
}

fn clockText(buf: []u8, left_ms: i64) []const u8 {
    const secs: i64 = @divFloor(left_ms + 999, 1000);
    return std.fmt.bufPrint(buf, "{d:0>2}:{d:0>2}", .{ @as(u64, @intCast(@divFloor(secs, 60))), @as(u64, @intCast(@mod(secs, 60))) }) catch "";
}

fn localTime(wall_ms: i64) c.struct_tm {
    var t: c.time_t = @intCast(@divFloor(wall_ms, 1000));
    var tm: c.struct_tm = undefined;
    _ = c.localtime_r(&t, &tm);
    return tm;
}

pub fn dayKey(wall_ms: i64) i32 {
    const tm = localTime(wall_ms);
    return (tm.tm_year + 1900) * 10000 + (tm.tm_mon + 1) * 100 + tm.tm_mday;
}

fn todayLabel(buf: []u8, wall_ms: i64) []const u8 {
    const tm = localTime(wall_ms);
    const days = [_][]const u8{ "SUN", "MON", "TUE", "WED", "THU", "FRI", "SAT" };
    const months = [_][]const u8{ "JAN", "FEB", "MAR", "APR", "MAY", "JUN", "JUL", "AUG", "SEP", "OCT", "NOV", "DEC" };
    return std.fmt.bufPrint(buf, "TODAY \u{00B7} {s} {d} {s}", .{ days[@intCast(@mod(tm.tm_wday, 7))], @as(u32, @intCast(tm.tm_mday)), months[@intCast(@mod(tm.tm_mon, 12))] }) catch "TODAY";
}

fn endsAt(buf: []u8, end_ms: i64) []const u8 {
    const tm = localTime(end_ms);
    return std.fmt.bufPrint(buf, "Ends at {d:0>2}:{d:0>2}", .{ @as(u32, @intCast(tm.tm_hour)), @as(u32, @intCast(tm.tm_min)) }) catch "";
}
