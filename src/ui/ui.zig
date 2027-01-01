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
//! **Layout** places children immediately in a `column` or `row`. Inside `flex` the UI measures
//! children together, wraps paragraphs at the assigned width and paints them when the region
//! closes. Use `custom` for drawing and input that depend on the resolved rectangle.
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

const meter = @import("metrics");
const std = @import("std");
const draw = @import("draw");
const text = @import("text");
const id_mod = @import("id.zig");
const theme_mod = @import("theme.zig");
const ring_mod = @import("ring.zig");
const event_mod = @import("event.zig");
const feel_mod = @import("feel.zig");
const button_mod = @import("button.zig");
const toggle_mod = @import("toggle.zig");
const segmented_mod = @import("segmented.zig");
const slider_mod = @import("slider.zig");
const progress_mod = @import("progress.zig");
const text_field_mod = @import("text_field.zig");
const text_area_mod = @import("text_area.zig");
const areas_mod = @import("areas.zig");
const clip_mod = @import("clip.zig");
const writing_mod = @import("writing.zig");
const slider_model = @import("slider_model.zig");
const scroll_mod = @import("scroll.zig");
const window_buttons_mod = @import("window_buttons.zig");
const window_mod = @import("window.zig");
const anim_mod = @import("anim.zig");
const drag_mod = @import("drag.zig");
const menu_mod = @import("menu.zig");
const files_mod = @import("files.zig");
const typing_mod = @import("typing.zig");
const motion_mod = @import("motion");
const layout = @import("layout.zig");
const flex_mod = @import("flex.zig");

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
    /// A flexible region can't be laid out: a size that is negative, not finite or out of order,
    /// a percentage outside 0 to 1, more than 16,384 boxes, an immediate placement or hit
    /// target inside a `flex` (use `custom`),
    /// or a `flex` opened while another region's `custom` paints. Nothing of the region is drawn.
    BadLayout,
};

/// How deep containers and scopes nest.
pub const max_depth = 32;
/// How many clicks can wait at once. They are handed out in the order they came, one a build.
pub const max_pending = 32;
/// Frames a widget's state is kept after it was last built.
pub const keep_frames = 3;
/// So many `Ui.modal` can lie on each other.
pub const max_modals = 4;
/// The most bytes a `paragraph` shows.
pub const max_paragraph = 4096;

/// Draw-list keys of a flexible box's clip are its place key mixed with this.
const clip_domain: u64 = 0x636c_6970_0000_0001;

/// The same for the lines between a box's children, mixed with the key of the child after it.
const line_domain: u64 = 0x6c69_6e65_0000_0001;
/// What is drawn in a layer without an id has the layer's id mixed with this.
const layer_domain: u64 = 0x6c61_7965_7200_0001;

/// A `custom` leaf's size outside a flexible region, where only the width has a parent to grow in.
/// A size where there is nothing to share out: `most` is what is left, or null.
pub fn immediateSize(s: Size, natural: f32, most: ?f32) f32 {
    const v = switch (s.rule) {
        .fixed => |v| v,
        .fit => natural,
        .grow => if (most) |m| @max(m, natural) else natural,
        .percent => |f| if (most) |m| f * m else natural,
    };
    return @min(@max(v, s.min), s.max);
}

/// What a stateful widget is, for queries (tests now, a screen reader later).
pub const Role = enum {
    /// A push button.
    button,
    /// Something that can be dragged (`Ui.handle`).
    handle,
    /// Something typed into (`Ui.textField`, `Ui.textTarget`).
    text,
    /// A switch that is on or off (`Ui.toggle`): `Node.checked` says which.
    toggle,
    /// A segmented control (`Ui.segmented`): the group of its choices, labelled with its own label.
    segmented,
    /// One choice of a segmented control: `Node.selected` says whether it is the one picked, and
    /// `Node.group` is its control's id.
    segment,
    /// A slider (`Ui.slider`): `Node.value` says where it is.
    slider,
    /// What the wheel and the touchpad scroll (`Ui.scrollArea`): `Node.value` is how far. It takes no press.
    scroll,
    /// Where the right button opens a menu (`Ui.menuArea`). It takes no other press.
    menu_area,
    /// A row of an open menu.
    item,
    /// One of several, chosen from a menu (`ButtonOptions.role`): `Node.value` is its place in the list.
    dropdown,
    /// A progress bar (`Ui.progressBar`): `Node.value` is how far it is, 0 to 1, or -1 while nobody knows. The pointer goes
    /// through it.
    progress,
    /// Something that has the arrow keys, Enter and Space while the keyboard is on it, and isn't typed into (`Ui.keyArea`).
    keys,
};

/// How a `Ui` starts.
pub const Options = struct {
    /// The fonts text is drawn with. Must outlive the `Ui`.
    fonts: *const text.Fonts,
    /// The look. Must outlive the `Ui`; call `invalidate` after changing it.
    theme: *const Theme = &Theme.dark,
    /// Animate hover and press. False (reduced motion) shows each state at once.
    motion: bool = true,
    /// Draw what moves between pixels (`draw.Glide`). False keeps everything on whole pixels.
    glide: bool = true,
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
    /// The same, with the cheapest way to draw it: what scrolled is moved (`Surface.damageChange`).
    change: draw.Change,
    /// Something is still moving or fading: build another frame when the display is ready for one
    /// (`Surface.animate(true)`), until this is false.
    animating: bool,
    /// When the next frame is due without any input: at the next one the display is ready for, at a
    /// time (`Loop.wakeAt`), or never.
    next: Next,
};

/// Alignment across a column, or on either axis of a `flex` box.
pub const Align = enum { start, center, end };

/// How one axis of a `flex` box or a `custom` leaf is sized: `.fit` (its content), `.grow` (its
/// content, then a share of what its parent has left), `.fixed(px)` or `.percent(fraction)` of its
/// parent's inner span, each clamped to `.min` and `.max`: `.{ .rule = .grow, .max = 320 }`.
pub const Size = layout.Size;

/// A box of a flexible region (`Ui.flex`): sized with its siblings once the region is complete,
/// so a row can give a paragraph what its fixed neighbours leave.
pub const Flex = struct {
    /// How its children follow each other: `.column`, `.row`, or `.stack` (on top of each other,
    /// the last painted last).
    dir: Dir = .column,
    /// Its width. The outermost box is sized inside the width its parent has left.
    w: Size = .fit,
    /// Its height. The outermost box is sized inside the height down to the window's bottom.
    h: Size = .fit,
    /// Space inside its edges, logical pixels.
    pad: f32 = 0,
    /// The same at its left and right edge alone, if that is different.
    pad_x: ?f32 = null,
    /// The same at its top and bottom edge alone, if that is different.
    pad_y: ?f32 = null,
    /// Space between its children along a row or column.
    gap: f32 = 0,
    /// A thin line (`Theme.rule`) between its children along a row or column, in the middle of the gap.
    lines: bool = false,
    /// Where children sit across a column (each one) or along a row (the whole group); in a stack, each.
    align_x: Align = .start,
    /// Where children sit across a row (each one) or along a column (the whole group); in a stack, each.
    align_y: Align = .start,
    /// In a row: children with text share one baseline, centred in the row with its group (`align_y`
    /// is not used); children without a baseline are centred.
    baseline: bool = false,
    /// Children are cut to its box, for drawing and for input alike.
    clip: bool = false,
    /// What is drawn behind its children. Without one only they are seen.
    surface: ?Surface = null,

    /// How children follow each other.
    pub const Dir = layout.Dir;

    fn node(f: Flex) layout.Node {
        return .{
            .dir = f.dir,
            .w = f.w,
            .h = f.h,
            .pad = .{ .left = f.pad_x orelse f.pad, .right = f.pad_x orelse f.pad, .top = f.pad_y orelse f.pad, .bottom = f.pad_y orelse f.pad },
            .gap = f.gap,
            .align_x = axisAlign(f.align_x),
            .align_y = if (f.baseline and f.dir == .row) .baseline else axisAlign(f.align_y),
            .overflow_x = if (f.clip) .clip else .visible,
            .overflow_y = if (f.clip) .clip else .visible,
        };
    }
};

fn axisAlign(a: Align) layout.Align {
    return switch (a) {
        .start => .start,
        .center => .center,
        .end => .end,
    };
}

/// Something the app draws itself (`Ui.custom`): how big it is.
pub const Leaf = struct {
    /// Its width's rule.
    w: Size = .fit,
    /// Its height's rule.
    h: Size = .fit,
    /// Its own size where it has room: what `.fit` gives, and the least `.fit` and `.grow` shrink
    /// to (use a `.min` below it, with `natural` 0, for something that may get narrower).
    natural: [2]f32 = .{ 0, 0 },
    /// Its first text baseline from its top, for a row that lines up baselines.
    baseline: ?f32 = null,
};

/// How `Ui.image` shows a picture.
pub const Image = struct {
    /// Its width's rule. `.fit` is one pixel of the picture for one of the screen.
    w: Size = .fit,
    /// Its height's rule.
    h: Size = .fit,
    /// How round its corners are, logical pixels.
    radius: f32 = 0,
    /// 1 is all of it, 0 nothing.
    opacity: f32 = 1,
    /// Shows all of it in this colour, for a symbol: only what it covers counts.
    ink: ?draw.Color = null,
};

/// Where a `custom` leaf ended up: draw in `rect`, and start its draw-list elements with `key`.
pub const Area = struct {
    /// Its box, logical pixels.
    rect: draw.Rect,
    /// A paint key for its drawing that stays the same from frame to frame (its place in its parent).
    key: u64,
};

/// What a box of a flexible region is drawn on (`Flex.surface`): a card, a dialog, a bar.
pub const Surface = struct {
    /// Its fill, edge and corners.
    style: draw.canvas.BoxStyle,
    /// What it casts on what is behind it.
    shadow: ?draw.canvas.Shadow = null,
};

/// How `Ui.modal` takes the window.
pub const ModalOptions = struct {
    /// So long after it came, presses, Enter and Space do nothing: they were meant for what was there before. Events nobody
    /// timed (`Ui.input`) always count.
    wait_ns: u64 = 0,
};

/// What `Ui.modal` says in each build.
pub const Modal = struct {
    /// Escape was pressed and nothing else took it: the person wants it gone. Once.
    left: bool = false,
    /// This build made it, or it wasn't in the frame on screen.
    fresh: bool = false,
    /// When it came: the start of its motion.
    since: u64 = 0,
};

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
    /// A toggle that is on.
    checked: bool = false,
    /// A segmented control's choice that is the one picked.
    selected: bool = false,
    /// The segmented control a choice belongs to, by id; null for anything else.
    group: ?Id = null,
    /// Tab stops here: false for the choices of a segmented control other than its one stop.
    tab_stop: bool = true,
    /// A slider's value; how far an area is scrolled.
    value: f32 = 0,
    /// The same as a part of the way, from 0 to 1.
    fraction: f32 = 0,
    /// The part of `rect` that its clips let show, logical pixels (rounded out to device pixels):
    /// where input can reach it. Empty when it is entirely clipped.
    visible: draw.Rect = .{},

    /// Its centre: where a test clicks it.
    pub fn center(n: Node) [2]f32 {
        return .{ n.rect.x + n.rect.w / 2, n.rect.y + n.rect.h / 2 };
    }

    /// The centre of the part of it that shows: where a person can click a clipped control.
    pub fn target(n: Node) [2]f32 {
        return .{ n.visible.x + n.visible.w / 2, n.visible.y + n.visible.h / 2 };
    }
};

/// A widget as the frame on screen shows it: what input finds. Only a frame that succeeds replaces it.
pub const Hit = struct {
    rect: draw.Rect,
    /// The clip it was drawn under, in device pixels: only the part of `rect` inside it is hit.
    clip: draw.DeviceRect,
    order: u32,
    role: Role,
    label_hash: u64,
    enabled: bool,
    focusable: bool,
    checked: bool = false,
    group: ?Id = null,
    tab_stop: bool = true,
    drags: bool = false,
    at_press: bool = false,
    value: f32 = 0,
    fraction: f32 = 0,
};

/// A clip that cuts nothing.
const everywhere: draw.DeviceRect = .{ .x0 = -(1 << 28), .y0 = -(1 << 28), .x1 = 1 << 28, .y1 = 1 << 28 };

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
    /// The clip in force where it was drawn this build (`Ui.drawn`), in device pixels.
    clip: draw.DeviceRect = everywhere,
    /// How far its hover and press show.
    feel: feel_mod.Feel = .{},
    /// A toggle that is on; a segmented control's choice that is picked. Set each build.
    checked: bool = false,
    /// The segmented control a choice belongs to. Set each build.
    group: ?Id = null,
    /// Tab stops here (false: a segmented control's choice other than its one stop). Set each build.
    tab_stop: bool = true,
    /// A text target that asks for its drags too (`Ui.textField`). Set each build.
    drags: bool = false,
    /// A button that does what it does when pressed, not when let go (`button.Options.at_press`). Set each build.
    at_press: bool = false,
    /// A slider's value, and where its thumb is, 0 to 1. Set each build.
    value: f32 = 0,
    fraction: f32 = 0,
    /// A switch's knob, or a segmented control's selection, on its way to its place.
    slide: anim_mod.Anim = .{},
    /// The choice a segmented control's selection last headed for, or null for none.
    pick: ?u32 = null,
    /// This build made it, or it wasn't built in the one before: nothing slides into place.
    fresh: bool = true,
    /// Where the frame on screen shows it, or null when that frame doesn't.
    hit: ?Hit = null,
};

/// A widget given its place this build, and the command it was drawn from: its clip is the one in
/// force there.
const Mark = struct { state: u32, cmd: u32 };

/// A click waiting to be taken, and when it happened (null: nobody said).
const Click = struct { id: Id, at: ?u64, serial: u64 };
const Taken = enum { none, click, drag, typing };

/// The wheel turned over the area `id`, or (null) it was pressed there.
const Turn = struct { id: Id, at: ?u64, what: ?event_mod.Scroll };

/// How `Ui.columnAt` places its children.
pub const ColumnAt = struct {
    /// Space inside its edges, logical pixels.
    pad: f32 = 0,
    /// Space between children.
    gap: f32 = 0,
    /// Where children sit across it.
    @"align": Align = .start,
    /// What sticks out of it is cut away, for drawing and for input alike.
    clip: bool = false,
};

const Open = struct {
    /// `flex`: a box of the region being recorded. `cell`: a `custom` leaf being painted, which
    /// places its children as a column from its top-left. `layer`: a column as big as the window.
    kind: enum { column, row, scope, flex, cell, layer },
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
    /// How far down it goes in the window, if it has a place of its own. Without one, to the window's bottom.
    bottom: ?f32 = null,
    /// For `layer`: its end takes the clip away that it came with.
    clip: bool = false,
    /// For `flex`: its node in the region's tree, and whether it is the region's outermost box.
    node: u32 = 0,
    root: bool = false,
};

/// A `Ui.modal` of a frame.
const Front = struct {
    id: Id,
    /// What had the keyboard before it came, and gets it back.
    back: ?Id,
    since: u64,
    wait: u64,
    /// The order of the first widget in it: those before it can't be used.
    floor: u32,
    /// Escape was pressed on it, and at what time.
    left: bool = false,
    left_at: ?u64 = null,
};

/// Finds a state by its id. A frame most often has its widgets in the order of the last one, and then this isn't asked. On
/// another page every widget is looked for: through all of the others that would take 25 million steps for
/// 5000 of them. So after a few it makes a table, which is good until the frame ends.
const Places = struct {
    /// Where a state is, plus one; 0 is empty. A power of two of them, at least half empty.
    slots: std.ArrayList(u32) = .empty,
    asked: u32 = 0,
    ready: bool = false,

    /// So many are looked for one by one, and so few always.
    const patience = 4;
    const few = 32;

    fn deinit(p: *Places, gpa: std.mem.Allocator) void {
        p.slots.deinit(gpa);
    }
    /// For a new frame: the states have moved since the last one.
    fn reset(p: *Places) void {
        p.asked = 0;
        p.ready = false;
    }

    fn find(p: *Places, gpa: std.mem.Allocator, states: []const WidgetState, id: Id) ?usize {
        if (!p.ready) {
            if (states.len > few) p.asked += 1;
            if (p.asked <= patience or !p.make(gpa, states)) {
                for (states, 0..) |*st, i| if (st.id == id) return i;
                return null;
            }
        }
        var at = p.first(id);
        while (p.slots.items[at] != 0) : (at = (at + 1) & (p.slots.items.len - 1)) {
            const i = p.slots.items[at] - 1;
            if (states[i].id == id) return i;
        }
        return null;
    }

    /// The last of `states` is new.
    fn added(p: *Places, gpa: std.mem.Allocator, states: []const WidgetState) void {
        if (!p.ready) return;
        if (states.len * 2 > p.slots.items.len) {
            _ = p.make(gpa, states);
        } else p.put(states, states.len - 1);
    }

    /// False without memory for it, or with more states than it can number.
    fn make(p: *Places, gpa: std.mem.Allocator, states: []const WidgetState) bool {
        p.ready = false;
        if (states.len >= std.math.maxInt(u32) / 4) return false;
        // Room for as many again, so that new ones don't soon ask for another.
        const n = std.math.ceilPowerOfTwoAssert(usize, @max(states.len, few) * 4);
        if (n > p.slots.items.len) {
            p.slots.clearRetainingCapacity();
            p.slots.ensureTotalCapacityPrecise(gpa, n) catch return false;
            p.slots.items.len = n;
        }
        @memset(p.slots.items, 0);
        for (0..states.len) |i| p.put(states, i);
        p.ready = true;
        return true;
    }

    fn put(p: *Places, states: []const WidgetState, i: usize) void {
        var at = p.first(states[i].id);
        while (p.slots.items[at] != 0) at = (at + 1) & (p.slots.items.len - 1);
        p.slots.items[at] = @intCast(i + 1);
    }

    fn first(p: *const Places, id: Id) usize {
        // An app may number its own widgets 1, 2, 3 or in steps of 4096.
        return @truncate((id *% 0x9e37_79b9_7f4a_7c15) >> 32 & (p.slots.items.len - 1));
    }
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
    /// What moves from frame to frame, drawn between pixels.
    glide: draw.Glide,
    /// Whether anything is.
    glides: bool,
    /// Widget states, in no particular order.
    states: std.ArrayList(WidgetState) = .empty,
    /// Where the next lookup starts: widgets come in the same order each frame.
    hint: usize = 0,
    /// Where each state is, for a frame whose widgets come in another order than the last one's.
    places: Places = .{},

    /// The frame being built, or the last one built.
    frame_no: u64 = 0,
    /// The last frame that succeeded: what its widgets showed (`WidgetState.hit`) is what input
    /// is matched against.
    shown_frame: u64 = 0,
    building: bool = false,
    info: FrameInfo = .{ .size = .{ 0, 0 }, .now = 0 },
    next_order: u32 = 0,
    stack: [max_depth]Open = undefined,
    depth: u32 = 0,
    /// Opens past `max_depth`, so their `end`s still balance.
    overflow: u32 = 0,
    /// Faces for the theme's text styles, picked at `beginFrame`.
    faces: struct { body: text.FaceId = 0, heading: text.FaceId = 0, button: text.FaceId = 0, note: text.FaceId = 0 } = .{},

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
    /// What was typed into text targets and waits to be taken; a slider's keys too.
    typing: typing_mod.Queue = .{},
    /// The slider or scroll bar the pointer holds, from the build that took the press to the one that takes the end.
    sliding: ?struct { id: Id, gesture: slider_model.Gesture } = null,
    /// What the wheel and the touchpad did and no area has taken yet.
    turns: [8]Turn = undefined,
    turn_len: usize = 0,
    /// The modifiers held now.
    mods: event_mod.Mods = .{},
    /// What a text field wants of the clipboard, and what came from there.
    clip: clip_mod.Clip = .{},
    /// The window as `window()` gives it, and what it is asked (window.zig).
    holding: window_mod.Hold = .{},
    /// Widgets before this place in the order stay usable under a modal (`keepUsable`), in this build and on the screen.
    keeps: u32 = 0,
    kept: u32 = 0,
    /// Its menus and tips.
    menus: menu_mod.Desk = .{},
    /// What it asks the desktop's file window for.
    files: files_mod.Desk = .{},
    /// The modals of the frame on screen, the topmost last, and those of the build.
    fronts: [max_modals]Front = undefined,
    front_len: usize = 0,
    coming: [max_modals]Front = undefined,
    coming_len: usize = 0,
    /// What this build wants the keyboard on (`focusOn`).
    wanted: ?Id = null,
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
    /// Each widget given its place this build, in draw order: `endFrame` finds their clips.
    marks: std.ArrayList(Mark) = .empty,
    /// The scale of the frame on screen: what the clips of its hits are in.
    shown_scale: draw.Scale = .one,
    /// The flexible region of this build (flex.zig): kept between frames for its storage.
    region: flex_mod.Region = .{},

    /// A UI whose memory comes from `gpa`.
    pub fn init(gpa: std.mem.Allocator, options: Options) Ui {
        return .{
            .gpa = gpa,
            .theme = options.theme,
            .fonts = options.fonts,
            .motion = options.motion,
            .list = .init(gpa),
            .damage = .init(gpa),
            .glide = .init(gpa),
            .glides = options.glide,
        };
    }

    /// Frees its memory.
    pub fn deinit(ui: *Ui) void {
        ui.list.deinit();
        ui.damage.deinit();
        ui.glide.deinit();
        ui.states.deinit(ui.gpa);
        ui.places.deinit(ui.gpa);
        ui.marks.deinit(ui.gpa);
        ui.region.deinit(ui.gpa);
        ui.clip.deinit(ui.gpa);
        ui.files.deinit();
        if (ui.menus.wish) |o| o.destroy();
        ui.menus.tip.words.deinit(ui.gpa);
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

    /// Draws with another theme from the next frame on, all of it. It is kept by reference: it must live as
    /// long as the `Ui`. Nothing happens when it already is this one (after changing its tokens in place, call
    /// `invalidate`).
    pub fn setTheme(ui: *Ui, theme: *const Theme) void {
        if (ui.theme == theme) return;
        ui.theme = theme;
        ui.invalidate();
    }

    /// Draws everything again next frame (new fonts, or a theme changed in place).
    pub fn invalidate(ui: *Ui) void {
        ui.damage.invalidate();
        ui.needs = true;
    }

    /// Builds again next frame because the app's state changed outside the UI's own input (a
    /// back gesture, a timer, a file read). Only what then looks different is redrawn.
    pub fn refresh(ui: *Ui) void {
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
        const timer = meter.start();
        defer meter.finish(.input, timer);
        const before = ui.needs;
        const before_holds = ui.holds();
        ui.needs = false;
        switch (ev) {
            .pointer_move => |pt| {
                ui.movePointer(pt);
                menu_mod.stirTip(ui, .moved, at);
                if (ui.drags.move(pt.x, pt.y, at)) ui.needs = true;
            },
            .pointer_press => |pr| {
                ui.movePointer(.{ .x = pr.x, .y = pr.y });
                menu_mod.stirTip(ui, .acted, at);
                if (pr.button == .left) ui.press(pr.x, pr.y, at);
                if (pr.button == .middle and ui.clip.middle and ui.active == null and !ui.early(at)) if (ui.hitTest(pr.x, pr.y)) |id| {
                    if (ui.shown(id)) |st| if (st.role == .text and st.enabled and st.drags) {
                        ui.focus = id;
                        ui.focus_visible = false;
                        ui.clip.press = .{ .of = id, .at = .{ pr.x, pr.y } };
                        ui.needs = true;
                    };
                };
                if (pr.button == .right) if (ui.topmost(pr.x, pr.y, .menu_area)) |id| {
                    ui.menus.second = .{ .of = id, .x = pr.x, .y = pr.y, .at = at };
                    ui.needs = true;
                };
            },
            .pointer_release => |pr| {
                if (pr.button == .left) if (ui.active) |a| {
                    // A text target is pressed to focus it, not clicked.
                    if (!ui.drags.release(pr.x, pr.y, at) and ui.hitTest(pr.x, pr.y) == a and !ui.isText(a) and ui.shown(a).?.role != .keys) ui.addClick(a, at);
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
            .scroll => |w| if (ui.pointer) |pt| {
                menu_mod.stirTip(ui, .acted, at);
                ui.addTurn(pt.x, pt.y, w, at);
            },
            .key => |k| {
                if (k.down) menu_mod.stirTip(ui, .acted, at);
                ui.onKey(k, at);
            },
            .modifiers => |m| {
                // A password field says it. And with Shift up the picking is over.
                if (m.caps != ui.mods.caps or (ui.clip.later and !m.shift)) ui.needs = true;
                ui.mods = m;
            },
            .window_focus => |in| {
                if (!in) ui.mods = .{};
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
            for (ui.states.items) |*st| if (st.id == id) if (st.hit) |h| if (h.enabled and feels(h.role)) {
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
        if (ui.early(at)) return;
        ui.addTurn(x, y, null, at);
        const hit = ui.hitTest(x, y) orelse return;
        const st = ui.shown(hit) orelse return;
        // A disabled widget takes the press (nothing behind it gets it) but does nothing.
        if (!st.enabled) return;
        if (st.at_press) {
            ui.focus = hit;
            ui.focus_visible = false;
            return ui.addClick(hit, at);
        }
        ui.active = hit;
        ui.armed = null;
        if (st.role == .handle or st.role == .slider or st.drags) {
            // What was typed into a field before the press is told from what is typed after it.
            if (st.drags) ui.drags.last_click += 1;
            ui.drags.mods = ui.mods;
            ui.drags.grab(hit, x, y, at);
        }
        if (st.focusable) ui.focus = hit;
        ui.focus_visible = false;
        ui.needs = true;
    }

    fn onKey(ui: *Ui, k: event_mod.KeyEvent, at: ?u64) void {
        const plain = !k.mods.ctrl and !k.mods.alt and !k.mods.super;
        if (k.down and (k.key == .enter or k.key == .space) and ui.early(at)) return;
        // A text target with focus takes its editing keys, and Space is its text, not a press.
        if (ui.focusedText()) |t| switch (k.key) {
            .enter, .escape, .backspace, .delete, .left, .right, .up, .down, .home, .end, .page_up, .page_down, .select_all, .copy, .cut, .paste, .undo, .redo => {
                if (k.down and ui.typing.addKey(t, k, ui.drags.last_click, at)) ui.needs = true;
                // Escape still lets go of a press.
                if (k.key != .escape) return;
            },
            .space => return,
            .tab, .other => {},
        };
        if (ui.focusedKeys()) |f| switch (k.key) {
            .left, .right, .up, .down, .home, .end, .page_up, .page_down, .enter, .space => if (!k.mods.alt and !k.mods.super) {
                if (!k.down) return;
                if (!ui.focus_visible) ui.needs = true;
                ui.focus_visible = true;
                if (ui.typing.addKey(f, k, ui.drags.last_click, at)) ui.needs = true;
                return;
            },
            else => {},
        };
        if (ui.focusedSlider()) |s| switch (k.key) {
            .left, .right, .up, .down, .home, .end => return if (k.down and plain and !k.mods.shift) ui.slideKey(s, k, at),
            // There is nothing to press on it.
            .enter, .space => return,
            else => {},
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
                } else if (ui.front_len > 0 and !k.repeat) {
                    const top = &ui.fronts[ui.front_len - 1];
                    top.left = true;
                    top.left_at = at;
                    ui.needs = true;
                }
            },
            // A segmented control's choice takes the arrows along its row, Home and End. Up and
            // Down are left alone: they will move between rows and scroll.
            .left, .right, .home, .end => if (k.down and plain and !k.mods.shift) ui.moveChoice(k.key, at),
            // They open a dropdown: its choices are above and below each other.
            .up, .down => if (k.down and !k.repeat and plain and !k.mods.shift) if (ui.focusedEnabled()) |f| {
                if (ui.shown(f).?.role != .dropdown) return;
                ui.addClick(f, at);
                ui.focus_visible = true;
                ui.needs = true;
            },
            .page_up, .page_down, .backspace, .delete, .select_all, .copy, .cut, .paste, .undo, .redo, .other => {},
        }
    }

    /// Moves focus and selection together from the focused choice of a segmented control to the
    /// next (`right`) or previous (`left`) one that can take focus, or the first (`home`) or last
    /// (`end`), skipping disabled and wholly clipped ones, without wrapping. The move is a click
    /// on the new choice: it is picked in the next build, in order with every other click.
    fn moveChoice(ui: *Ui, key: event_mod.Key, at: ?u64) void {
        const f = ui.focusedEnabled() orelse return;
        const cur = ui.shown(f) orelse return;
        if (cur.role != .segment) return;
        const g = cur.group orelse return;
        var to: ?Id = null;
        var to_order: u32 = 0;
        for (ui.states.items) |*st| {
            const h = st.hit orelse continue;
            if (h.role != .segment or h.group != g or !h.enabled or !h.focusable) continue;
            const better = switch (key) {
                .right => h.order > cur.order and (to == null or h.order < to_order),
                .left => h.order < cur.order and (to == null or h.order > to_order),
                .home => to == null or h.order < to_order,
                .end => to == null or h.order > to_order,
                else => false,
            };
            if (better) {
                to = st.id;
                to_order = h.order;
            }
        }
        // The keyboard is in use, at the end too.
        if (!ui.focus_visible) ui.needs = true;
        ui.focus_visible = true;
        const t = to orelse return;
        if (t == f and cur.checked) return;
        // Space held on the choice it leaves lets go without picking it.
        ui.armed = null;
        ui.focus = t;
        ui.addClick(t, at);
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

    /// What has the keys and isn't typed into, with focus in the frame on screen.
    fn focusedKeys(ui: *const Ui) ?Id {
        const f = ui.focusedEnabled() orelse return null;
        const h = ui.shown(f) orelse return null;
        return if (h.role == .keys) f else null;
    }

    /// The slider with focus in the frame on screen.
    fn focusedSlider(ui: *const Ui) ?Id {
        const f = ui.focusedEnabled() orelse return null;
        const h = ui.shown(f) orelse return null;
        return if (h.role == .slider) f else null;
    }

    /// Keeps a key for the slider `id`, unless the pointer holds it.
    fn slideKey(ui: *Ui, id: Id, k: event_mod.KeyEvent, at: ?u64) void {
        if (!ui.focus_visible) ui.needs = true;
        ui.focus_visible = true;
        if (ui.active == id) return;
        // Counted like a click: a drag that comes after it is told from one that came before.
        ui.drags.last_click += 1;
        if (ui.typing.addKey(id, k, ui.drags.last_click, at)) ui.needs = true;
    }

    /// The next thing done to the slider `id`, oldest first (slider.zig).
    pub fn sliderInput(ui: *Ui, id: Id) ?union(enum) { key: event_mod.KeyEvent, drag: drag_mod.Drag } {
        const key_first = ui.typing.first() == id and
            (!ui.drags.waiting() or ui.typing.firstAfterClick() <= ui.drags.queue[0].after_click);
        if (key_first) if (ui.typed(.{ .id = id, .focused = true, .ring = false, .hovered = false })) |got| switch (got) {
            .key => |k| return .{ .key = k },
            .text => {},
        };
        return .{ .drag = ui.dragged(.{ .id = id, .held = false, .hovered = false }) orelse return null };
    }

    /// The next thing done to the text field `id`, oldest first (text_field.zig).
    pub fn fieldInput(ui: *Ui, id: Id) ?union(enum) { typed: typing_mod.Typed, drag: drag_mod.Drag } {
        const typed_first = ui.typing.first() == id and
            (!ui.drags.waiting() or ui.typing.firstAfterClick() < ui.drags.queue[0].after_click);
        if (typed_first) if (ui.typed(.{ .id = id, .focused = true, .ring = false, .hovered = false })) |t| return .{ .typed = t };
        // Null too while something else that was dragged first waits: then the next build has it.
        return .{ .drag = ui.dragged(.{ .id = id, .held = false, .hovered = false }) orelse return null };
    }

    /// What was pasted into the text field `id`. Good until the next `beginFrame`.
    pub fn takePasted(ui: *Ui, id: Id) ?[]const u8 {
        if (ui.took == .click) return null;
        const words = ui.clip.pastedInto(id) orelse return null;
        ui.caused(.typing, null);
        return words;
    }

    /// Where in the text field `id` the middle button went down, in the window.
    pub fn middlePress(ui: *Ui, id: Id) ?[2]f32 {
        const at = ui.clip.press orelse return null;
        // One wish at a time, and after what was typed before it.
        if (at.of != id or ui.clip.wants != .nothing or ui.took == .click) return null;
        ui.clip.press = null;
        ui.caused(.typing, null);
        return at.at;
    }

    /// Whether the middle button pastes into text fields, as it does unless this says no: what was picked last in any app, and
    /// what is picked here is handed on for the others. `zui.run` follows the desktop (`Options.middle_paste`).
    pub fn setMiddlePaste(ui: *Ui, on: bool) void {
        ui.clip.middle = on;
    }

    /// What a text field wants of the clipboard, once: for the platform, after `endFrame` (`zui.run` does it).
    /// The words to copy are good until the next `beginFrame`. Nobody asking, it is forgotten there.
    pub fn takeClip(ui: *Ui) ?clip_mod.Clip.Wish {
        return ui.clip.take();
    }

    /// What was on the clipboard, for the field that asked for it (`takeClip` gave `.paste`), however late it
    /// comes. It goes in where the caret is then. Nothing to paste: don't call it.
    pub fn paste(ui: *Ui, words: []const u8) void {
        ui.clip.bring(ui.gpa, words) catch return;
        ui.needs = true;
    }

    /// Whether the pointer is over something typed into, or picks words in it: it looks like a caret there.
    pub fn overText(ui: *const Ui) bool {
        const h = ui.shown(ui.active orelse ui.hot orelse return false) orelse return false;
        return h.role == .text and h.enabled;
    }

    /// Lets go of `id`, a slider or something typed into: what waits for it goes.
    pub fn letGo(ui: *Ui, id: Id) void {
        if (ui.sliding) |s| if (s.id == id) {
            ui.sliding = null;
        };
        ui.drags.drop(id);
        ui.typing.drop(id);
    }

    fn isText(ui: *const Ui, id: Id) bool {
        const st = ui.shown(id) orelse return false;
        return st.role == .text;
    }

    /// The topmost widget at (x, y) in the frame on screen (left and top edges in), counting only
    /// the part of each that its clips left visible: the device pixel under the point must be one
    /// the frame could paint it in.
    fn hitTest(ui: *const Ui, x: f32, y: f32) ?Id {
        return ui.topmost(x, y, null);
    }

    /// The order of the first widget of the frame on screen that can be used: 0, or where the topmost modal begins.
    fn floor(ui: *const Ui) u32 {
        return if (ui.front_len > 0) ui.fronts[ui.front_len - 1].floor else 0;
    }

    /// Whether a press at `at` comes too soon after the topmost modal to be meant for it.
    fn early(ui: *const Ui, at: ?u64) bool {
        if (ui.front_len == 0) return false;
        const top = &ui.fronts[ui.front_len - 1];
        return (at orelse return false) < top.since +| top.wait;
    }

    /// The topmost of the areas of one role (`.scroll`, `.menu_area`), or of everything else.
    fn topmost(ui: *const Ui, x: f32, y: f32, areas: ?Role) ?Id {
        var best: ?Id = null;
        var top: u32 = 0;
        const low = ui.floor();
        for (ui.states.items) |*st| {
            const h = st.hit orelse continue;
            if (h.role == .progress or (h.order < low and (h.order >= ui.kept or h.focusable))) continue;
            if ((if (h.role == .scroll or h.role == .menu_area) h.role else null) != areas) continue;
            if (!h.rect.contains(x, y) or !visible(h.clip, ui.shown_scale, x, y)) continue;
            if (best == null or h.order > top) {
                best = st.id;
                top = h.order;
            }
        }
        return best;
    }

    /// Keeps a turn of the wheel (or a press) for the scroll area at (x, y).
    fn addTurn(ui: *Ui, x: f32, y: f32, what: ?event_mod.Scroll, at: ?u64) void {
        const id = ui.topmost(x, y, .scroll) orelse return;
        if (!(ui.shown(id) orelse return).enabled) return;
        ui.needs = true;
        if (ui.turn_len == ui.turns.len) {
            // A very slow frame: the last ones count as one, so no way is lost.
            const last = &ui.turns[ui.turn_len - 1];
            const more = what orelse return;
            if (last.id == id) if (last.what) |*w| {
                w.dx += more.dx;
                w.dy += more.dy;
                for (&w.notches, more.notches) |*n, m| n.* += m;
                for (&w.lifted, more.lifted) |*l, m| l.* = m;
                last.at = at;
            };
            return;
        }
        ui.turns[ui.turn_len] = .{ .id = id, .at = at, .what = what };
        ui.turn_len += 1;
    }

    /// The oldest thing the wheel did to the scroll area `id` (scroll.zig).
    pub fn nextTurn(ui: *Ui, id: Id) ?Turn {
        for (ui.turns[0..ui.turn_len], 0..) |t, i| if (t.id == id) {
            ui.turn_len -= 1;
            std.mem.copyForwards(Turn, ui.turns[i..ui.turn_len], ui.turns[i + 1 ..][0 .. ui.turn_len - i]);
            return t;
        };
        return null;
    }

    /// How the frame on screen shows widget `id`, if it does.
    fn shown(ui: *const Ui, id: Id) ?Hit {
        for (ui.states.items) |*st| if (st.id == id) return st.hit;
        return null;
    }

    /// Where the frame on screen shows widget `id`, if it does.
    pub fn shownAt(ui: *const Ui, id: Id) ?draw.Rect {
        return if (ui.shown(id)) |h| h.rect else null;
    }

    fn focusedEnabled(ui: *const Ui) ?Id {
        const f = ui.focus orelse return null;
        const st = ui.shown(f) orelse return null;
        return if (st.enabled and st.focusable) f else null;
    }

    /// Moves focus to the next (or previous) focusable widget of the frame on screen, wrapping. A
    /// segmented control is one stop: Tab leaves it for the next widget, and enters it at its stop.
    fn moveFocus(ui: *Ui, forward: bool) void {
        const now: ?Hit = if (ui.focus) |f| ui.shown(f) else null;
        const cur: ?u32 = if (now) |st| (if (st.focusable) st.order else null) else null;
        const group: ?Id = if (now) |st| st.group else null;
        var best: ?*const WidgetState = null;
        var wrap: ?*const WidgetState = null;
        const low = ui.floor();
        for (ui.states.items) |*st| {
            const h = st.hit orelse continue;
            if (!h.focusable or !h.tab_stop or h.order < low) continue;
            if (group != null and h.group == group) continue;
            if (forward) {
                if (wrap == null or h.order < wrap.?.hit.?.order) wrap = st;
                if (cur) |c| if (h.order > c and (best == null or h.order < best.?.hit.?.order)) {
                    best = st;
                };
            } else {
                if (wrap == null or h.order > wrap.?.hit.?.order) wrap = st;
                if (cur) |c| if (h.order < c and (best == null or h.order > best.?.hit.?.order)) {
                    best = st;
                };
            }
        }
        // Nothing else to go to: a segmented control alone keeps focus at its stop.
        const to = best orelse wrap orelse if (group) |g| ui.stopOf(g) else null;
        ui.focus = if (to) |t| t.id else null;
    }

    /// The Tab stop of the segmented control `group` in the frame on screen.
    fn stopOf(ui: *const Ui, group: Id) ?*const WidgetState {
        for (ui.states.items) |*st| if (st.hit) |h| if (h.group == group and h.focusable and h.tab_stop) return st;
        return null;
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
        const timer = meter.start();
        defer meter.finish(.begin, timer);
        ui.frame_no += 1;
        ui.building = true;
        ui.info = info;
        ui.needs = false;
        // The build after one that took an event shows what that event changed.
        if (ui.took == .none) ui.cause = null;
        ui.took = .none;
        ui.typing.compact();
        ui.clip.begin(ui.gpa);
        ui.files.begin();
        ui.menus.last = null;
        ui.coming_len = 0;
        ui.wanted = null;
        ui.asked = .rest;
        ui.err = null;
        ui.next_order = 0;
        ui.keeps = 0;
        ui.holding.ask = null;
        ui.overflow = 0;
        ui.hint = 0;
        ui.places.reset();
        ui.list.reset();
        ui.marks.clearRetainingCapacity();
        ui.region.reset();
        ui.faces = .{
            .body = ui.fonts.byWeight(ui.theme.body.weight),
            .heading = ui.fonts.byWeight(ui.theme.heading.weight),
            .button = ui.fonts.byWeight(ui.theme.button.weight),
            .note = ui.fonts.byWeight(ui.theme.note.weight),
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
    ///
    /// A frame that fails is never shown, so input goes on finding what the last frame that
    /// succeeded showed: its widgets where they were, with their clips. Nothing it left out counts
    /// as gone, and nothing is given back: an action the view already took stays taken.
    pub fn endFrame(ui: *Ui) Error!Output {
        const timer = meter.start();
        defer meter.finish(.end, timer);
        if (!ui.building) return error.NoFrame;
        if (ui.depth != 1 or ui.overflow != 0) ui.fail(error.Unbalanced);
        ui.building = false;
        const now = ui.info.now;
        const frame = ui.frame_no;

        const buffer = ui.info.scale.bufferSize(ui.info.size[0], ui.info.size[1]);
        var fading = false;
        for (ui.states.items) |*st| {
            if (st.seen == frame and (st.feel.moving(now) or st.slide.moving(now))) fading = true;
        }
        var change: draw.Change = .{ .region = .{}, .todo = .{} };
        // A frame that failed is never shown, so nothing glides from it.
        if (ui.glides and ui.err == null) ui.glide.mark(&ui.list, ui.info.scale, fading or ui.asked == .frame);
        const damage_timer = meter.start();
        if (ui.err == null) change = ui.damage.changes(&ui.list, ui.info.scale, buffer[0], buffer[1]) catch |e| blk: {
            ui.fail(e);
            break :blk change;
        };
        meter.finish(.damage, damage_timer);
        if (ui.err) |e| {
            ui.damage.invalidate();
            ui.needs = true;
            return e;
        }

        // If nobody asked for the oldest event, don't let it block the queue. Do this
        // before removing vanished widgets so we don't discard the next widget's event.
        if (ui.took == .none) {
            if (ui.dragFirst()) {
                const id = ui.drags.queue[0].id;
                // In the middle of the drag: it ends here, and the next build may ask.
                if (ui.drags.skip(id)) {
                    if (ui.active == id) ui.active = null;
                    ui.needs = true;
                }
            } else if (ui.typingFirst()) {
                ui.typing.drop(ui.typing.first().?);
            } else if (ui.click_len > 0) ui.dropClicks(ui.clicks[0].id);
        }

        // The field that asked for it had its turn, unless another event came first.
        if (ui.clip.arrived) if (ui.took == .none) ui.clip.drop() else {
            ui.needs = true;
        };

        // The same for what was picked in a menu, and for a press of the right or the middle button.
        if (ui.clip.press != null) if (ui.took == .none) {
            ui.clip.press = null;
        } else {
            ui.needs = true;
        };
        if (ui.took == .none) {
            ui.menus.picked = null;
            ui.menus.second = null;
        } else if (ui.menus.picked != null or ui.menus.second != null) ui.needs = true;
        menu_mod.endTip(ui);
        // And for the files that came.
        if (ui.files.end(ui.took == .none)) ui.needs = true;

        // An area that was built has taken its own.
        ui.turn_len = 0;

        // Each widget's clip, from the clip commands drawn before it, as replay meets them.
        ui.clipMarks(.whole(buffer[0], buffer[1]));

        ui.changeFronts(frame);
        const refocus = ui.nextFocus(frame);

        // Widgets that are gone: their clicks go, and a press, Space or focus on them ends. The
        // rest become what input finds until the next frame that succeeds.
        var i: usize = 0;
        while (i < ui.states.items.len) {
            const st = &ui.states.items[i];
            // A failed build must not cancel a press or move focus on the frame still shown.
            if (st.seen != frame or !st.enabled) {
                if (ui.active == st.id) ui.active = null;
            }
            if (st.seen != frame or !st.focusable) {
                if (ui.armed == st.id) ui.armed = null;
                if (ui.focus == st.id) {
                    ui.focus = refocus;
                    ui.needs = true;
                }
            }
            if (st.seen != frame) {
                st.hit = null;
                ui.dropClicks(st.id);
                ui.letGo(st.id);
                if (st.seen + keep_frames < frame) {
                    _ = ui.states.swapRemove(i);
                    continue;
                }
            } else {
                st.hit = .{
                    .rect = st.rect,
                    .clip = st.clip,
                    .order = st.order,
                    .role = st.role,
                    .label_hash = st.label_hash,
                    .enabled = st.enabled,
                    .focusable = st.focusable,
                    .checked = st.checked,
                    .group = st.group,
                    .tab_stop = st.tab_stop,
                    .drags = st.drags,
                    .at_press = st.at_press,
                    .value = st.value,
                    .fraction = st.fraction,
                };
            }
            i += 1;
        }
        ui.shown_frame = frame;
        ui.kept = ui.keeps;
        ui.shown_scale = ui.info.scale;
        const next: Next = if (fading) .frame else ui.asked;
        ui.animating = next == .frame;
        ui.fading = fading;
        ui.wake = next.deadline();
        if (ui.click_len > 0 or ui.drags.waiting() or ui.typing.waiting()) ui.needs = true;
        for (ui.fronts[0..ui.front_len]) |f| if (f.left) {
            ui.needs = true;
        };
        // The layout may have moved a widget under a still pointer: one more frame shows the
        // new hover (research 2026-12-09 §2).
        ui.rehover();
        return .{ .list = &ui.list, .damage = change.region, .change = change, .animating = ui.animating, .next = next };
    }

    /// The clip in force at this point of the build, in device pixels, never past the window: what of the
    /// next thing drawn would show. It walks what was drawn so far. In a flexible region it is known once
    /// the region is placed (in a `custom` leaf's `draw`).
    pub fn clipNow(ui: *const Ui) draw.DeviceRect {
        const buffer = ui.info.scale.bufferSize(ui.info.size[0], ui.info.size[1]);
        var clips: draw.list.ClipStack = .init(.whole(buffer[0], buffer[1]));
        for (ui.list.commands.items) |*cmd| clips.apply(cmd, ui.info.scale);
        return clips.top;
    }

    /// Draws the ring of a control the app draws itself, when the keyboard is on it: outside `rect`, or as
    /// far inside as the window and the clips make it (ring.zig). `radius` and the theme's exponent are the
    /// control's own corners. Last, over the control.
    pub fn focusRing(ui: *Ui, rect: draw.Rect, radius: f32) void {
        ring_mod.paint(ui, rect, radius, ui.theme.exponent) catch ui.fail(error.OutOfMemory);
    }

    /// Gives each widget `drawn` this build the clip in force where it was drawn: one walk of the
    /// list with the clip stack replay and damage use.
    fn clipMarks(ui: *Ui, whole: draw.DeviceRect) void {
        var clips: draw.list.ClipStack = .init(whole);
        const commands = ui.list.commands.items;
        var c: usize = 0;
        for (ui.marks.items) |m| {
            while (c < m.cmd) : (c += 1) clips.apply(&commands[c], ui.info.scale);
            const st = &ui.states.items[m.state];
            st.clip = clips.top;
            // A fully clipped control has no visible focus target. Pointer capture is
            // independent, so an ongoing drag can still travel outside this clip.
            if (st.focusable and st.rect.snap(ui.info.scale).meet(st.clip).isEmpty()) st.focusable = false;
        }
        // A segmented control whose stop is clipped away moves its stop to a choice that shows.
        for (ui.marks.items) |m| {
            const st = &ui.states.items[m.state];
            const g = st.group orelse continue;
            if (!st.tab_stop or st.focusable) continue;
            st.tab_stop = false;
            for (ui.marks.items) |o| {
                const other = &ui.states.items[o.state];
                if (other.group == g and other.focusable) {
                    other.tab_stop = true;
                    break;
                }
            }
        }
    }

    /// The modals of this build become those on screen. One that came takes the keyboard and every press; when it goes, the
    /// keyboard is back where it was. `focusOn` has the last word.
    fn changeFronts(ui: *Ui, frame: u64) void {
        const old = ui.fronts[0..ui.front_len];
        const new = ui.coming[0..ui.coming_len];
        const low = if (new.len > 0) new[new.len - 1].floor else 0;
        const had = ui.focus;
        if (new.len < old.len) ui.focus = old[new.len].back;
        const came = for (new) |n| {
            const was = for (old) |o| {
                if (o.id == n.id) break true;
            } else false;
            if (!was) break true;
        } else false;
        if (came) {
            ui.focus = null;
            ui.armed = null;
            if (ui.active) |a| if (ui.builtAt(a, frame)) |st| if (st.order < low) {
                ui.drags.cancel(null);
                ui.active = null;
                ui.needs = true;
            };
        }
        if (ui.wanted) |w| if (ui.builtAt(w, frame)) |st| if (st.focusable and st.order >= low) {
            ui.focus = w;
        };
        if (ui.focus != had) ui.needs = true;
        @memcpy(ui.fronts[0..new.len], new);
        ui.front_len = new.len;
    }

    /// The state of `id`, if `frame` built it.
    fn builtAt(ui: *const Ui, id: Id, frame: u64) ?*const WidgetState {
        for (ui.states.items) |*st| if (st.id == id) return if (st.seen == frame) st else null;
        return null;
    }

    /// Where focus goes when its widget disappears: the stop of the segmented control it was a
    /// choice of, else the first focusable widget built after the one that came before it, else the
    /// last one, else nowhere. Places are compared with those of the frame shown, before this
    /// build's become them: others may go in the same build.
    fn nextFocus(ui: *const Ui, frame: u64) ?Id {
        const id = ui.focus orelse return null;
        const gone = for (ui.states.items) |*st| {
            if (st.id == id) break st;
        } else return null;
        const low = ui.floor();
        const stood = if (gone.hit) |h| h.order else gone.order;
        if (if (gone.hit) |h| h.group else gone.group) |g| for (ui.states.items) |*st| {
            if (st.seen == frame and st.group == g and st.focusable and st.tab_stop) return st.id;
        };
        // The nearest widget before it that is still there, in this build's order.
        var ahead: ?*const WidgetState = null;
        for (ui.states.items) |*st| {
            const h = st.hit orelse continue;
            if (st.seen != frame or st.id == id or h.order >= stood) continue;
            if (ahead == null or h.order > ahead.?.hit.?.order) ahead = st;
        }
        var after: ?*const WidgetState = null;
        var last: ?*const WidgetState = null;
        for (ui.states.items) |*st| {
            if (st.seen != frame or !st.focusable or !st.tab_stop or st.order < low) continue;
            if (last == null or st.order > last.?.order) last = st;
            if (ahead) |a| if (st.order <= a.order) continue;
            if (after == null or st.order < after.?.order) after = st;
        }
        const to = after orelse last orelse return null;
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
    /// and takes no place in the layout (`place` does). Later ones are on top. Only the part the
    /// clips in force let show takes a press (`draw.List.pushClip`); a drag that began there goes on
    /// outside them. In a flexible region call this from `custom` once the box has a place.
    /// Take what happened to it with `dragged`.
    pub fn handle(ui: *Ui, key: []const u8, rect: draw.Rect) drag_mod.Handle {
        const id = id_mod.of(ui.scopeId(), key);
        if (ui.claim(id, .handle, key)) |st| {
            st.rect = rect;
            st.enabled = true;
            st.focusable = false;
            ui.drawn(st);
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
    ///
    /// Ask in every build while the handle is there. What a build doesn't ask for is thrown away, and
    /// the drag is over: a view that had taken its beginning gets a `.cancel` when it asks again.
    pub fn dragged(ui: *Ui, h: drag_mod.Handle) ?drag_mod.Drag {
        if (ui.took == .click or !(ui.dragFirst() or ui.drags.owes(h.id))) return null;
        const d = ui.drags.next(h.id) orelse return null;
        ui.caused(.drag, if (d.timed) d.at else null);
        return d;
    }

    /// Makes `rect` something typed into, known by `key` in the current scope: a press on it or Tab
    /// gives it focus, and then typing goes to it. It draws nothing and takes no place in the layout
    /// (`place` does); the app draws the text and, while `focused`, a caret. As for `handle`, only
    /// its visible part takes a press. In a flexible region call this from `custom` once the
    /// box has a place. Take what was typed with `typed`.
    pub fn textTarget(ui: *Ui, key: []const u8, rect: draw.Rect) typing_mod.Target {
        const id = id_mod.of(ui.scopeId(), key);
        if (ui.claim(id, .text, key)) |st| {
            st.rect = rect;
            st.enabled = true;
            st.focusable = true;
            ui.drawn(st);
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

    /// Makes `rect` something that is pressed, as a button is, and that the app draws: a card, a row of a list. Known by `key` in the
    /// current scope. It draws nothing and takes no place in the layout, and what is built after it lies over it. See areas.zig.
    ///
    /// ```zig
    /// const p = ui.pressArea("card", rect, .{});
    /// if (p.clicked) s.open(app);
    /// ```
    pub fn pressArea(ui: *Ui, key: []const u8, rect: draw.Rect, options: areas_mod.PressOptions) areas_mod.Pressed {
        return areas_mod.pressArea(ui, key, rect, options);
    }

    /// Makes `rect` something the keyboard can be on and that isn't typed into: a grid, a board. A press on it or Tab brings the
    /// keyboard there, and then it has the arrows, Home, End, Page Up, Page Down, Enter and Space: take them with `typed`. It draws
    /// nothing and takes no place in the layout. See areas.zig.
    pub fn keyArea(ui: *Ui, key: []const u8, rect: draw.Rect) typing_mod.Target {
        return areas_mod.keyArea(ui, key, rect);
    }

    // ── layout ───────────────────────────────────────────────────────────────────────────────

    /// Opens a column: children go one under the other. Close it with `end`. Inside a `flex`, it is a
    /// flexible column: as wide as its parent column (or its content in a row), as tall as its content.
    pub fn column(ui: *Ui, style: Container) void {
        if (ui.flexible()) {
            const nodes = ui.region.tree.nodes.items;
            const parent = ui.container().node;
            const in_row = parent < nodes.len and nodes[parent].dir == .row;
            return ui.flex(.{ .dir = .column, .w = if (in_row) .fit else .grow, .pad = style.pad, .gap = style.gap, .align_x = style.@"align" });
        }
        ui.open(.column, style);
    }

    /// Opens a row: children go one after the other, left to right. Close it with `end`. Inside a
    /// `flex`, it is a flexible row that fits its content, and shrinks it when its parent is narrower.
    pub fn row(ui: *Ui, style: Container) void {
        if (ui.flexible()) return ui.flex(.{ .dir = .row, .pad = style.pad, .gap = style.gap });
        ui.open(.row, style);
    }

    /// Opens a box of a flexible region; close it with `end`. Outside a region it starts one in the
    /// place the next child would get, as wide as what is left there.
    ///
    /// In a region nothing has a place until the outermost `flex` ends: then every box is sized
    /// (`Size`), paragraphs wrap at the widths they got, and everything is placed and drawn.
    /// `column`, `row`, `label`, `heading`, `paragraph`, `button` and `scope` work inside, and
    /// `custom` draws anything else into the box it gets. A button takes its click at once; it
    /// shows it where the region puts it. The view is called once: nothing is built twice to be
    /// measured.
    ///
    /// ```zig
    /// ui.flex(.{ .dir = .row, .w = .grow, .gap = 8 });
    /// defer ui.end();
    /// if (ui.button("Apply", .{})) s.applied = true; // keeps its width
    /// ui.paragraph("{s}", .{s.note}); // takes the rest, and wraps in it
    /// ```
    pub fn flex(ui: *Ui, style: Flex) void {
        const r = &ui.region;
        const what: @FieldType(flex_mod.Item, "what") = .{ .box = .{ .clip = style.clip, .lines = style.lines, .surface = style.surface } };
        if (ui.flexible()) {
            const parent = ui.container();
            const key = ui.childKey(parent);
            parent.count += 1;
            // No room, no box: `end` closes only what has a place on the stack.
            if (!ui.push()) return;
            const index = r.open(ui.gpa, style.node(), .{ .key = key, .what = what });
            ui.stack[ui.depth - 1] = .{ .kind = .flex, .scope = ui.stack[ui.depth - 2].scope, .key = key, .node = index orelse 0 };
            return;
        }
        if (r.painting) {
            // Another region's `custom` is painting: its storage is in use. A scope keeps `end` balanced.
            ui.fail(error.BadLayout);
            return ui.scope(@as(u8, 0));
        }
        const parent = ui.container();
        const at = ui.peek(parent);
        const key = std.hash.Wyhash.hash(parent.key, std.mem.asBytes(&parent.count));
        if (!ui.push()) return;
        r.reset();
        r.recording = true;
        r.area = .{ .x = at[0], .y = at[1], .w = at[2], .h = @max((parent.bottom orelse @as(f32, @floatFromInt(ui.info.size[1]))) - at[1], 0) };
        _ = r.open(ui.gpa, style.node(), .{ .key = key, .what = what });
        ui.stack[ui.depth - 1] = .{ .kind = .flex, .scope = ui.stack[ui.depth - 2].scope, .key = key, .node = 0, .root = true };
    }

    /// Something the app draws itself, `leaf` big: `paint(ctx, ui, area)` draws it into the box it
    /// gets. In a flexible region that is when the region is placed, in its order among the rest;
    /// elsewhere it is placed (`place`) and painted at once. `ctx` is a pointer that must stay valid
    /// until then (the app's state, usually). `paint` is called once a frame, never to measure.
    ///
    /// While `paint` runs, the box is a column from its top-left: `available` is its width,
    /// `place` and the widgets go inside it, and `handle` and `textTarget` take its clips. Start
    /// its own drawing with `ui.list.element(area.key)`. It can't open another `flex`.
    pub fn custom(ui: *Ui, leaf: Leaf, ctx: anytype, comptime paint: fn (@TypeOf(ctx), *Ui, Area) void) void {
        const Ctx = @TypeOf(ctx);
        if (@typeInfo(Ctx) != .pointer) @compileError("custom: ctx must be a pointer, such as the app's state");
        const Paint = struct {
            fn call(p: *anyopaque, u: *Ui, a: Area) void {
                paint(@ptrCast(@alignCast(p)), u, a);
            }
        };
        const c: flex_mod.Custom = .{ .ctx = @ptrCast(@constCast(ctx)), .paint = &Paint.call, .scope = ui.scopeId() };
        if (ui.flexible()) {
            const box: layout.Node = .{ .w = leaf.w, .h = leaf.h, .content = .{
                .w = leaf.natural[0],
                .h = leaf.natural[1],
                .baseline = leaf.baseline,
            } };
            return flex_mod.record(ui, box, .{ .custom = c });
        }
        const most = ui.available();
        const w = immediateSize(leaf.w, leaf.natural[0], most);
        const h = immediateSize(leaf.h, leaf.natural[1], null);
        const key = ui.placeKey();
        ui.paintCell(ui.place(w, h), key, c);
    }

    /// A picture the app has, such as an icon from `zui.icon`. Its pixels must stay until the frame is painted, and its `id` say
    /// when they change. Without a size of its own it lies pixel on pixel, wherever its place is: made for `px(24)` pixels it is
    /// 24 wide, and as sharp as it was made.
    pub fn image(ui: *Ui, pixels: draw.canvas.Image, style: Image) void {
        const f = ui.info.scale.factor();
        const natural = [2]f32{ @as(f32, @floatFromInt(pixels.width)) / f, @as(f32, @floatFromInt(pixels.height)) / f };
        const p: flex_mod.Picture = .{ .pixels = pixels, .style = style };
        if (ui.flexible()) {
            return flex_mod.record(ui, .{ .w = style.w, .h = style.h, .content = .{ .w = natural[0], .h = natural[1] } }, .{ .image = p });
        }
        const key = ui.placeKey();
        ui.paintImage(ui.place(immediateSize(style.w, natural[0], ui.available()), immediateSize(style.h, natural[1], null)), key, &p);
    }

    /// `logical` in pixels of the screen, whole: how big to make a picture that is to be so big.
    pub fn px(ui: *const Ui, logical: f32) u32 {
        return @intFromFloat(@min(@max(@round(ui.info.scale.px(logical)), 0), 16384));
    }

    /// Where `picture` lies at about `x`, `y` with one of its pixels on each of the screen. It starts on a whole one, or each
    /// would be mixed from two.
    pub fn onPixels(ui: *const Ui, picture: draw.canvas.Image, x: f32, y: f32) draw.Rect {
        const s = ui.info.scale;
        const f = s.factor();
        return .{ .x = s.snap(x) / f, .y = s.snap(y) / f, .w = @as(f32, @floatFromInt(picture.width)) / f, .h = @as(f32, @floatFromInt(picture.height)) / f };
    }

    fn paintImage(ui: *Ui, rect: draw.Rect, key: u64, p: *const flex_mod.Picture) void {
        if (p.pixels.width == 0 or p.pixels.height == 0 or !(p.style.opacity > 0)) return;
        const s = ui.info.scale;
        const f = s.factor();
        var at = rect;
        if (@abs(rect.w * f - @as(f32, @floatFromInt(p.pixels.width))) < 0.51 and @abs(rect.h * f - @as(f32, @floatFromInt(p.pixels.height))) < 0.51) at = ui.onPixels(p.pixels, rect.x, rect.y);
        ui.list.element(key) catch return ui.fail(error.OutOfMemory);
        var pixels = p.pixels;
        if (p.style.ink) |ink| pixels.ink = ink;
        ui.list.image(.{ .rect = at, .radius = p.style.radius, .image = pixels, .opacity = p.style.opacity }) catch ui.fail(error.OutOfMemory);
    }

    /// Wrapped text, formatted (`std.fmt`) like `label`: as many lines as it needs at its width,
    /// broken at spaces and explicit newlines. Empty lines keep their height. Shows up to 4096
    /// bytes in whole grapheme clusters and 256 lines. In a flexible
    /// region it grows to take the width its neighbours leave (never narrower than its widest
    /// word) and is wrapped once, at that width. Elsewhere it wraps at `available`.
    pub fn paragraph(ui: *Ui, comptime fmt: []const u8, args: anytype) void {
        ui.wrapped(.{ .face = ui.faces.body, .size = ui.theme.body.size }, ui.theme.text, fmt, args);
    }

    /// Like `paragraph`, in the theme's smaller and quieter letters: what explains something, and needn't be read.
    pub fn note(ui: *Ui, comptime fmt: []const u8, args: anytype) void {
        ui.wrapped(.{ .face = ui.faces.note, .size = ui.theme.note.size }, ui.theme.dim, fmt, args);
    }

    /// Like `paragraph`, in a style and colour of your own: a title that may need two lines. `line` is the one that is cut instead.
    pub fn lines(ui: *Ui, style: theme_mod.TextStyle, face: text.FaceId, color: draw.Color, words: []const u8) void {
        ui.wrapped(.{ .face = face, .size = style.size }, color, "{s}", .{words});
    }

    fn wrapped(ui: *Ui, style: text.Style, color: draw.Color, comptime fmt: []const u8, args: anytype) void {
        const r = &ui.region;
        const span = ui.formatInto(max_paragraph, fmt, args) orelse return;
        const words = r.bytesOf(span);
        const face = ui.fonts.get(style.face);
        const lh = face.lineHeight(style.size);
        if (ui.flexible()) {
            const e = flex_mod.extent(ui.fonts, style, words);
            const box: layout.Node = .{ .w = .grow, .content = .{ .w = e[0], .min_w = e[1], .h = lh, .baseline = face.ascent(style.size) } };
            return flex_mod.record(ui, box, .{ .paragraph = .{ .style = style, .color = color, .bytes = span } });
        }
        // Not kept: drawn now, so the bytes go back once they are in the list.
        defer r.bytes.items.len = span.start;
        const most = ui.available();
        const n = flex_mod.wrapParagraph(ui.fonts, style, words, most, &r.wrapped);
        var widths: [flex_mod.max_lines]f32 = undefined;
        var widest: f32 = 0;
        for (r.wrapped[0..n], widths[0..n]) |ln, *w| {
            w.* = text.measure(ui.fonts, style, ln);
            widest = @max(widest, w.*);
        }
        const key = ui.placeKey();
        const rect = ui.place(@min(widest, most), @as(f32, @floatFromInt(@max(n, 1))) * lh);
        ui.list.element(key) catch return ui.fail(error.OutOfMemory);
        for (r.wrapped[0..n], widths[0..n], 0..) |ln, w, k| {
            flex_mod.addLine(ui, style, rect, rect.y + @as(f32, @floatFromInt(k)) * lh, color, ln, w, flex_mod.runsLeft(words, ln));
        }
    }

    /// Whether the next child goes into a flexible region (`flex`): it gets its place when the
    /// region ends, so `place` can't give one now (use `custom`).
    pub fn flexible(ui: *Ui) bool {
        return ui.container().kind == .flex;
    }

    /// Opens an id scope: widgets inside get ids from `key` and their labels, so the same label
    /// can repeat across scopes (a "Remove" button on every row of a list). `key` is a string
    /// or a plain value (an integer row id). Close it with `end`.
    pub fn scope(ui: *Ui, key: anytype) void {
        if (!ui.push()) return;
        const parent = ui.stack[ui.depth - 2];
        ui.stack[ui.depth - 1] = .{ .kind = .scope, .scope = id_mod.ofValue(parent.scope, key), .key = parent.key };
    }

    /// Opens a layer: a column as big as the window, over everything built before it. What is in it lies on top for the eye
    /// and for the pointer, and takes no room from the rest. Close it with `end`, and call it at the end of the view: what comes
    /// after it lies over it. Widgets in it have an id scope of their own, named `key`. Not inside a `flex`.
    pub fn layer(ui: *Ui, key: []const u8) void {
        if (ui.region.recording or ui.region.painting) {
            // A scope keeps `end` balanced.
            ui.fail(error.BadLayout);
            return ui.scope(key);
        }
        if (!ui.push()) return;
        const id = id_mod.of(ui.stack[ui.depth - 2].scope, key);
        ui.stack[ui.depth - 1] = .{ .kind = .layer, .scope = id, .key = id ^ layer_domain, .avail = @floatFromInt(ui.info.size[0]) };
    }

    /// Opens a column in `rect`, a place of your own: it takes no room in the layout, and a `flex` in it can be as high as it is.
    /// Widgets in it have an id scope of their own, named `key`: a string, or a plain value such as a row's id. Close it with `end`.
    /// Not inside a `flex`; in the `paint` of a `custom` it works, and then a `flex` in it doesn't.
    ///
    /// ```zig
    /// ui.columnAt(file.id, rect, .{ .pad = 12, .gap = 4, .clip = true });
    /// defer ui.end();
    /// ui.label("{s}", .{file.name});
    /// ```
    pub fn columnAt(ui: *Ui, key: anytype, rect: draw.Rect, style: ColumnAt) void {
        if (ui.region.recording) {
            // A scope keeps `end` balanced.
            ui.fail(error.BadLayout);
            return ui.scope(key);
        }
        if (!ui.push()) return;
        const id = id_mod.ofValue(ui.stack[ui.depth - 2].scope, key);
        const pad = @max(style.pad, 0);
        const clip = style.clip and if (ui.list.pushClip(rect)) |_| true else |e| blk: {
            ui.fail(e);
            break :blk false;
        };
        ui.stack[ui.depth - 1] = .{
            .kind = .layer,
            .scope = id,
            .key = id ^ layer_domain,
            .x = rect.x + pad,
            .y = rect.y + pad,
            .avail = @max(rect.w - 2 * pad, 0),
            .bottom = rect.bottom() - pad,
            .clip = clip,
            .style = .{ .gap = @max(style.gap, 0), .@"align" = style.@"align" },
        };
    }

    /// A `layer` that has the window to itself as long as it is built: what was built before it takes no press, no wheel, no
    /// hover and no key. Tab stays in it. The keyboard is on nothing in it until Tab or `focusOn`; when it goes, the keyboard
    /// is back where it was. Close it with `end`. `zui.parts.dialog` is made with it.
    ///
    /// ```zig
    /// if (s.asking) {
    ///     const m = ui.modal("ask", .{});
    ///     defer ui.end();
    ///     if (m.left) s.asking = false; // Escape
    ///     ...
    /// }
    /// ```
    ///
    /// Keys that the app itself listens to still come to the app.
    pub fn modal(ui: *Ui, key: []const u8, options: ModalOptions) Modal {
        const deep = ui.overflow;
        ui.layer(key);
        if (ui.overflow != deep or ui.container().kind != .layer) return .{};
        if (ui.coming_len == max_modals) {
            ui.fail(error.TooDeep);
            return .{};
        }
        const id = ui.scopeId();
        const shown_before: ?*Front = for (ui.fronts[0..ui.front_len]) |*f| {
            if (f.id == id) break f;
        } else null;
        // One that takes the place of another gives the keyboard back to where that one had it from.
        const back = if (ui.front_len > ui.coming_len) ui.fronts[ui.coming_len].back else ui.focus;
        var f: Front = if (shown_before) |b| b.* else .{ .id = id, .back = back, .since = ui.eventTime(), .wait = 0, .floor = 0 };
        f.wait = options.wait_ns;
        f.floor = ui.next_order;
        const said: Modal = .{
            .left = f.left and ui.took == .none and ui.click_len == 0,
            .fresh = shown_before == null,
            .since = f.since,
        };
        if (said.left) {
            ui.caused(.click, f.left_at);
            f.left = false;
            shown_before.?.left = false;
        }
        ui.coming[ui.coming_len] = f;
        ui.coming_len += 1;
        return said;
    }

    /// Puts the keyboard on the widget called `name` (its label or its key) in the current scope, when this frame is done: in the
    /// build in which a page or a dialog comes. Nothing happens if there is none, or if it can't have it.
    pub fn focusOn(ui: *Ui, name: []const u8) void {
        ui.wanted = id_mod.of(ui.scopeId(), name);
    }

    /// Closes the last `column`, `row`, `flex`, `layer` or `scope`. Closing the outermost `flex` sizes,
    /// places and draws its region.
    pub fn end(ui: *Ui) void {
        if (ui.overflow > 0) {
            ui.overflow -= 1;
            return;
        }
        if (ui.depth <= 1) return ui.fail(error.Unbalanced);
        const done = ui.stack[ui.depth - 1];
        // A `custom` painting closed more than it opened: its box stays open until it returns.
        if (done.kind == .cell) return ui.fail(error.Unbalanced);
        ui.depth -= 1;
        switch (done.kind) {
            .scope => return,
            .layer => {
                if (done.clip) ui.list.popClip() catch ui.fail(error.OutOfMemory);
                return;
            },
            .flex => {
                ui.region.close(done.node);
                if (done.root) ui.finishRegion();
                return;
            },
            else => {},
        }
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
            .bottom = if (parent.bottom) |b| b - pad else null,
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

    /// The innermost column, row, flexible box or custom box.
    pub fn container(ui: *Ui) *Open {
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

    /// The width a new child of the innermost container may take. In a flexible region, nothing
    /// is sized yet: the width the region may take, an upper bound.
    pub fn available(ui: *Ui) f32 {
        const c = ui.container();
        if (c.kind == .flex) return ui.region.area.w;
        return ui.peek(c)[2];
    }

    /// Reserves a `w` × `h` rectangle for the next child (aligned as its column says). For
    /// widgets built outside zui. In a flexible region there is no place yet: it fails with
    /// `error.BadLayout` and gives an empty rectangle (use `custom`).
    pub fn place(ui: *Ui, w: f32, h: f32) draw.Rect {
        const c = ui.container();
        if (c.kind == .flex) {
            ui.fail(error.BadLayout);
            return .{ .x = ui.region.area.x, .y = ui.region.area.y };
        }
        return ui.advance(c, @max(w, 0), @max(h, 0), true);
    }

    /// The paint key for the next child without an id: its parent's key and its place.
    pub fn placeKey(ui: *Ui) u64 {
        return ui.childKey(ui.container());
    }

    fn childKey(ui: *Ui, c: *const Open) u64 {
        _ = ui;
        return std.hash.Wyhash.hash(c.key ^ 0x7465_7874, std.mem.asBytes(&c.count));
    }

    /// Formats into the region's bytes, at most `limit`, whole clusters.
    fn formatInto(ui: *Ui, limit: usize, comptime fmt: []const u8, args: anytype) ?flex_mod.Span {
        const r = &ui.region;
        // Four more bytes: the code point after the limit decides where the last cluster ends.
        r.bytes.ensureUnusedCapacity(ui.gpa, limit + 4) catch {
            ui.fail(error.OutOfMemory);
            return null;
        };
        var w: std.Io.Writer = .fixed(r.bytes.unusedCapacitySlice()[0 .. limit + 4]);
        w.print(fmt, args) catch {};
        const words = text.graphemePrefix(utf8Prefix(w.buffered()), limit);
        const start = r.bytes.items.len;
        r.bytes.items.len += words.len;
        return .{ .start = @intCast(start), .len = @intCast(words.len) };
    }

    /// The outermost `flex` ended: size and place its tree, give it its place in its parent, and
    /// draw it.
    fn finishRegion(ui: *Ui) void {
        const r = &ui.region;
        r.recording = false;
        if (r.broken) return ui.fail(error.OutOfMemory);
        r.solve(ui.gpa, ui.fonts) catch |e| return ui.fail(switch (e) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.BadLayout,
        });
        const root = r.solver.boxes()[0].rect;
        const placed = ui.advance(ui.container(), root.w, root.h, true);
        r.painting = true;
        defer r.painting = false;
        ui.paintRegion(placed.x - root.x, placed.y - root.y);
    }

    /// Draws the region's items in tree order, each in its box moved by (`dx`, `dy`), with a clip
    /// around the children of each box that clips.
    fn paintRegion(ui: *Ui, dx: f32, dy: f32) void {
        const r = &ui.region;
        const nodes = r.tree.nodes.items;
        const boxes = r.solver.boxes();
        // Where each open clip ends: one past its box's last descendant.
        var ends: [max_depth]u32 = undefined;
        var clips: usize = 0;
        for (r.items.items, boxes, 0..) |*item, b, iu| {
            const i: u32 = @intCast(iu);
            while (clips > 0 and ends[clips - 1] <= i) : (clips -= 1) ui.list.popClip() catch ui.fail(error.OutOfMemory);
            const rect: draw.Rect = .{ .x = b.rect.x + dx, .y = b.rect.y + dy, .w = b.rect.w, .h = b.rect.h };
            switch (item.what) {
                .box => |*bx| {
                    if (bx.surface) |*sf| {
                        ui.list.element(item.key) catch ui.fail(error.OutOfMemory);
                        ui.list.box(rect, sf.style, sf.shadow) catch ui.fail(error.OutOfMemory);
                    }
                    if (bx.lines) ui.linesBetween(i, dx, dy);
                    if (bx.clip and clips < ends.len) {
                        ui.list.element(item.key ^ clip_domain) catch ui.fail(error.OutOfMemory);
                        ui.list.pushClip(rect) catch ui.fail(error.OutOfMemory);
                        ends[clips] = nodes[i].end;
                        clips += 1;
                    }
                },
                .line => |ln| {
                    ui.list.element(item.key) catch ui.fail(error.OutOfMemory);
                    _ = text.render.addMeasured(&ui.list, ui.fonts, ln.style, rect.x, rect.y, ln.color, r.bytesOf(ln.bytes), ln.width, flex_mod.Region.most(ln.width, rect.w)) catch
                        ui.fail(error.OutOfMemory);
                },
                .paragraph => |p| {
                    ui.list.element(item.key) catch ui.fail(error.OutOfMemory);
                    const lh = ui.fonts.get(p.style.face).lineHeight(p.style.size);
                    for (r.lines.items[p.lines.start..][0..p.lines.len], 0..) |ln, k| {
                        const top = rect.y + @as(f32, @floatFromInt(k)) * lh;
                        flex_mod.addLine(ui, p.style, rect, top, p.color, r.bytesOf(ln.bytes), ln.width, ln.rtl);
                    }
                },
                .button => |*bt| bt.paint(ui, rect, bt),
                .toggle => |*tg| tg.paint(ui, rect, tg),
                .segmented => |*sg| sg.paint(ui, rect, sg),
                .slider => |*sl| sl.paint(ui, rect, sl),
                .progress => |*pb| pb.paint(ui, rect, pb),
                .image => |*p| ui.paintImage(rect, item.key, p),
                .custom => |c| ui.paintCell(rect, item.key, c),
            }
        }
        while (clips > 0) : (clips -= 1) ui.list.popClip() catch ui.fail(error.OutOfMemory);
    }

    /// A thin line between each two children of the box `of`, one device pixel or more and on whole ones.
    fn linesBetween(ui: *Ui, of: u32, dx: f32, dy: f32) void {
        const nodes = ui.region.tree.nodes.items;
        const n = &nodes[of];
        if (n.dir == .stack) return;
        const boxes = ui.region.solver.boxes();
        const s = ui.info.scale;
        const thin = s.line(1) / s.factor();
        const r = boxes[of].rect;
        var before = of + 1;
        if (before >= n.end) return;
        while (nodes[before].end < n.end) {
            const next = nodes[before].end;
            const a = boxes[before].rect;
            const b = boxes[next].rect;
            const at: draw.Rect = if (n.dir == .column)
                .{ .x = r.x + n.pad.left + dx, .y = s.snap((a.y + a.h + b.y) / 2 + dy) / s.factor(), .w = @max(r.w - n.pad.left - n.pad.right, 0), .h = thin }
            else
                .{ .x = s.snap((a.x + a.w + b.x) / 2 + dx) / s.factor(), .y = r.y + n.pad.top + dy, .w = thin, .h = @max(r.h - n.pad.top - n.pad.bottom, 0) };
            ui.list.element(ui.region.items.items[next].key ^ line_domain) catch return ui.fail(error.OutOfMemory);
            ui.list.box(at, .{ .fill = ui.theme.rule }, null) catch return ui.fail(error.OutOfMemory);
            before = next;
        }
    }

    /// Runs a `custom` paint function in `rect`, with a column there for what it places.
    fn paintCell(ui: *Ui, rect: draw.Rect, key: u64, c: flex_mod.Custom) void {
        if (!ui.push()) {
            // The app writes no `end` for this one.
            ui.overflow -= 1;
            return;
        }
        const depth = ui.depth;
        const overflow = ui.overflow;
        ui.stack[depth - 1] = .{ .kind = .cell, .scope = c.scope, .key = key, .x = rect.x, .y = rect.y, .avail = rect.w };
        c.paint(c.ctx, ui, .{ .rect = rect, .key = key });
        if (ui.depth != depth or ui.overflow != overflow) {
            ui.fail(error.Unbalanced);
            ui.overflow = overflow;
        }
        ui.depth = depth - 1;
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

    /// A switch labelled `words`, on while `value.*` is true. A click on it (its label too), Enter,
    /// or Space released on it flips `value.*`, and returns true in that build; it returns false
    /// otherwise, and never changes `value.*` by itself: `_ = ui.toggle("Blur behind", &s.blur);`.
    pub fn toggle(ui: *Ui, words: []const u8, value: *bool) bool {
        return toggle_mod.toggle(ui, words, value, .{});
    }

    /// `toggle` with options: a `.key` for a label that changes or repeats, and `.enabled`.
    pub fn toggleWith(ui: *Ui, words: []const u8, value: *bool, options: toggle_mod.Options) bool {
        return toggle_mod.toggle(ui, words, value, options);
    }

    /// A segmented control labelled `words`: one of `choices` is picked, the one at `index.*`.
    /// Picking another (a click, Enter or Space on it, or the arrows) sets `index.*` and returns true
    /// in that build; it returns false otherwise and never changes `index.*` by itself. An index
    /// outside `choices` shows nothing picked until the person picks one. See segmented.zig.
    ///
    /// ```zig
    /// const sides = [_]zui.ui.Choice{ .{ .label = "Left" }, .{ .label = "Bottom" }, .{ .label = "Right" } };
    /// _ = ui.segmented("Panel position", &s.panel, &sides, .{});
    /// ```
    pub fn segmented(ui: *Ui, words: []const u8, index: *usize, choices: []const segmented_mod.Choice, options: segmented_mod.Options) bool {
        return segmented_mod.segmented(ui, words, index, choices, options);
    }

    /// Tabs: the pages of a window, `choices[index.*]` being the one that is open. True in the build in which the person went to
    /// another. It is a segmented control in another look (segmented.zig): one stop for Tab, and the arrows go along it. `words`
    /// isn't drawn.
    ///
    /// ```zig
    /// _ = ui.tabs("Pages", &s.page, &.{ .{ .label = "General" }, .{ .label = "Sound" } }, .{});
    /// switch (s.page) { ... }
    /// ```
    pub fn tabs(ui: *Ui, words: []const u8, index: *usize, choices: []const segmented_mod.Choice, options: segmented_mod.TabsOptions) bool {
        return segmented_mod.segmented(ui, words, index, choices, .{ .look = .tabs, .key = options.key, .enabled = options.enabled });
    }

    /// A bar that shows how far something is: `done` from 0 to 1, or null while nobody knows. See progress.zig. `words` isn't
    /// drawn.
    ///
    /// ```zig
    /// ui.progressBar("Copying", s.copied, .{});
    /// ```
    pub fn progressBar(ui: *Ui, words: []const u8, done: ?f32, options: progress_mod.Options) void {
        progress_mod.progressBar(ui, words, done, options);
    }

    /// A slider labelled `words`: `value.*` between `options.min` and `options.max`, 0 to 1 unless they say
    /// otherwise. Dragging it, a press on its rail, or the arrows, Home and End set `value.*` and return true
    /// in that build; it returns false otherwise and never changes `value.*` by itself. See slider.zig.
    ///
    /// ```zig
    /// _ = ui.slider("Volume", &s.volume, .{ .show = zui.ui.slider.percent });
    /// ```
    pub fn slider(ui: *Ui, words: []const u8, value: *f32, options: slider_mod.Options) bool {
        return slider_mod.slider(ui, words, value, options);
    }

    /// A line of text people type in, which the app keeps in `state`: with everything they expect of one, from
    /// picking words with the pointer to the clipboard and undo. `words` names it (it isn't drawn). Says what
    /// the person did with it since the last build. See text_field.zig.
    ///
    /// ```zig
    /// if (ui.textField("Search", &s.search, .{ .hint = "Search" }).changed) s.find();
    /// ```
    pub fn textField(ui: *Ui, words: []const u8, state: *text_field_mod.TextField, options: text_field_mod.Options) writing_mod.Said {
        return text_field_mod.textField(ui, words, state, options);
    }

    /// `textField` in `rect`, taking no place in the layout: for an app that places its own things.
    pub fn textFieldAt(ui: *Ui, words: []const u8, rect: draw.Rect, state: *text_field_mod.TextField, options: text_field_mod.Options) writing_mod.Said {
        return text_field_mod.textFieldAt(ui, words, rect, state, options);
    }

    /// Several lines people type in, which the app keeps in `state`: a note, a message. As a text field in all else. See
    /// text_area.zig.
    ///
    /// ```zig
    /// if (ui.textArea("Note", &s.note, .{ .rows = 6, .width = .grow }).changed) s.saveLater();
    /// ```
    pub fn textArea(ui: *Ui, words: []const u8, state: *text_area_mod.TextArea, options: text_area_mod.Options) writing_mod.Said {
        return text_area_mod.textArea(ui, words, state, options);
    }

    /// `textArea` in `rect`, taking no place in the layout.
    pub fn textAreaAt(ui: *Ui, words: []const u8, rect: draw.Rect, state: *text_area_mod.TextArea, options: text_area_mod.Options) writing_mod.Said {
        return text_area_mod.textAreaAt(ui, words, rect, state, options);
    }

    /// Makes `rect` something the wheel and the touchpad scroll, known by `key` in the current scope, and
    /// works out `Scroll.offset` for this frame. Call it before drawing what scrolls. It draws nothing and
    /// takes no press, but one there stops what rolls. As for `handle`, only its visible part counts, and in a
    /// flexible region it goes into a `custom`. See scroll.zig.
    pub fn scrollArea(ui: *Ui, key: []const u8, rect: draw.Rect, axes: scroll_mod.Axes) void {
        scroll_mod.area(ui, key, rect, axes);
    }

    /// The bar of the area `rect` whose content is `content` high (or wide, for a bar across), drawn over it.
    /// Dragging it or a press beside its thumb scrolls. It sets `Scroll.most`, so call it once the content's
    /// height is known, also when all of it fits: then it draws nothing.
    pub fn scrollBar(ui: *Ui, key: []const u8, rect: draw.Rect, s: *scroll_mod.Scroll, content: f32, look: scroll_mod.Bar) void {
        scroll_mod.bar(ui, key, rect, s, content, look);
    }

    /// The window this is the content of: its title, whether it is maximized, where the person has the buttons. For a bar
    /// of the app's own.
    pub fn window(ui: *const Ui) *const window_mod.Window {
        return &ui.holding.now;
    }

    /// Says how the window is now, for `window`. `zui.run` does it. What `title` points to must stay.
    pub fn setWindow(ui: *Ui, now: window_mod.Window) void {
        if (ui.holding.set(now)) ui.needs = true;
    }

    /// Asks the window to do something: to close, or to come along with the pointer. `zui.run` does it after this build.
    pub fn askWindow(ui: *Ui, what: window_mod.Ask) void {
        ui.holding.ask = what;
    }

    /// What the window was asked in the build that just ended, once: for the platform, after `endFrame`.
    pub fn takeWindowAsk(ui: *Ui) ?window_mod.Ask {
        defer ui.holding.ask = null;
        return ui.holding.ask;
    }

    /// Makes `rect` what one takes hold of the window by, as its bar: dragging it moves the window, a double click makes it as
    /// large as the screen and back, and the right button opens the desktop's menu for it. It draws nothing. Widgets after it lie on
    /// top of it. One in a window, known by `key` in the current scope.
    pub fn windowGrip(ui: *Ui, key: []const u8, rect: draw.Rect) void {
        window_mod.grip(ui, key, rect);
    }

    /// What was built so far stays usable by the mouse while a `modal` has the window, where nothing of the modal lies over it,
    /// but for what the keyboard can be on. For the bar of the window: one that asks something can still be moved out of the way.
    pub fn keepUsable(ui: *Ui) void {
        ui.keeps = ui.next_order;
    }

    /// Minimize, maximize and close in the app's own title bar, over whatever is there. Returns the one
    /// that was clicked, once. See window_buttons.zig.
    pub fn windowButtons(ui: *Ui, where: window_buttons_mod.WindowButtons, style: window_buttons_mod.Style) ?window_buttons_mod.Button {
        return window_buttons_mod.show(ui, where, style);
    }

    /// One line of words in the container: in a flexible region it is cut with "…" if it gets less than its width.
    pub fn line(ui: *Ui, style: theme_mod.TextStyle, face: text.FaceId, color: draw.Color, words: []const u8) void {
        const ts: text.Style = .{ .face = face, .size = style.size };
        if (ui.flexible()) {
            // Kept whole until the region is placed; cut with "…" if it gets less than its width.
            const full = text.measure(ui.fonts, ts, words);
            const f = ui.fonts.get(face);
            const dots = @min(full, text.measure(ui.fonts, ts, text.ellipsis));
            const span = ui.region.copy(ui.gpa, words) orelse return ui.fail(error.OutOfMemory);
            const box: layout.Node = .{ .content = .{ .w = full, .min_w = dots, .h = f.lineHeight(style.size), .baseline = f.ascent(style.size) } };
            return flex_mod.record(ui, box, .{ .line = .{ .style = ts, .color = color, .bytes = span, .width = full } });
        }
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
        } else found = ui.places.find(ui.gpa, items, id);
        const index = found orelse blk: {
            ui.states.append(ui.gpa, .{ .id = id, .role = role, .label_hash = 0 }) catch {
                ui.fail(error.OutOfMemory);
                return null;
            };
            ui.places.added(ui.gpa, ui.states.items);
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
        st.fresh = found == null or st.seen + 1 != ui.frame_no;
        if (st.fresh) {
            st.feel = .{};
            st.slide = .{};
            st.pick = null;
        }
        st.checked = false;
        st.group = null;
        st.tab_stop = true;
        st.drags = false;
        st.at_press = false;
        st.clip = everywhere;
        st.role = role;
        st.label_hash = std.hash.Wyhash.hash(0, visible_label);
        st.seen = ui.frame_no;
        st.order = ui.next_order;
        ui.next_order += 1;
        ui.hint = index + 1;
        if (role != .segment) ui.menus.last = id;
        return st;
    }

    /// Notes that `st` (from `claim`) has its `rect` for this frame and is drawn from here on:
    /// input finds it only where the clip in force now (`draw.List.pushClip`) lets it show. A
    /// widget never marked `drawn` is hit anywhere in its `rect`. In a flexible region
    /// register hit areas from a `custom` paint callback, after placement.
    pub fn drawn(ui: *Ui, st: *const WidgetState) void {
        // During recording neither the position nor the clip of this region is known.
        if (ui.region.recording) return ui.fail(error.BadLayout);
        ui.marks.append(ui.gpa, .{ .state = ui.indexOf(st), .cmd = @intCast(ui.list.commands.items.len) }) catch
            ui.fail(error.OutOfMemory);
    }

    /// The place of `st` among the states, for what is drawn later: the states may have moved by then.
    pub fn indexOf(ui: *const Ui, st: *const WidgetState) u32 {
        return @intCast((@intFromPtr(st) - @intFromPtr(ui.states.items.ptr)) / @sizeOf(WidgetState));
    }

    /// The widget `index` (`indexOf`), claimed earlier, is at `rect` and drawn from here on, over what was drawn before.
    pub fn placeState(ui: *Ui, index: ?u32, rect: draw.Rect) void {
        const st = &ui.states.items[index orelse return];
        st.rect = rect;
        ui.raiseState(index);
        ui.drawn(st);
    }

    /// The widget `index` lies over what was drawn before it, and Tab comes to it after that.
    pub fn raiseState(ui: *Ui, index: ?u32) void {
        ui.states.items[index orelse return].order = ui.next_order;
        ui.next_order += 1;
    }

    // ── menus ────────────────────────────────────────────────────────────────────────────────

    /// A button that opens a menu with `items` below it when it is pressed. Gives the `MenuItem.id` of the row that was
    /// picked, once. The menu is in a window of its own (`zui.run`, or `runner.Popups` in an app with its own loop).
    pub fn menuButton(ui: *Ui, words: []const u8, items: []const menu_mod.Item, options: button_mod.Options) ?u32 {
        const id = id_mod.of(ui.scopeId(), options.key orelse words);
        var o = options;
        o.at_press = true;
        o.held = options.held or ui.menus.open == id;
        if (button_mod.button(ui, words, o)) if (ui.shown(id)) |h| {
            _ = menu_mod.open(ui, id, .{ .below = h.rect }, items, ui.focus_visible);
        };
        return ui.takePicked(id);
    }

    /// Opens a menu with `items` where the right button is pressed in `rect`. Gives the id of the row that was picked, once.
    /// Widgets in `rect` go on as they are. The topmost area under the pointer counts.
    pub fn contextMenu(ui: *Ui, key: []const u8, rect: draw.Rect, items: []const menu_mod.Item) ?u32 {
        if (ui.menuArea(key, rect)) |p| ui.openMenu(key, .{ .point = p }, items);
        return ui.pickedIn(key);
    }

    /// Where the right button was just pressed in `rect`, for a menu that depends on what is there: give it to
    /// `openMenu` in the same build.
    pub fn menuArea(ui: *Ui, key: []const u8, rect: draw.Rect) ?[2]f32 {
        const last = ui.menus.last;
        defer ui.menus.last = last;
        const id = menuId(ui, key);
        const st = ui.claim(id, .menu_area, key) orelse return null;
        st.rect = rect;
        ui.drawn(st);
        const s = ui.menus.second orelse return null;
        if (s.of != id or ui.took != .none or ui.click_len > 0) return null;
        ui.menus.second = null;
        ui.caused(.click, s.at);
        return .{ s.x, s.y };
    }

    /// Opens a menu with a copy of `items`; what is picked comes out of `pickedIn` with the same key.
    pub fn openMenu(ui: *Ui, key: []const u8, at: menu_mod.At, items: []const menu_mod.Item) void {
        // Opened with the keyboard, below what has it: then the keyboard goes on in it.
        _ = menu_mod.open(ui, menuId(ui, key), at, items, at != .point and ui.focus_visible);
    }

    /// The id of the row that was picked in the menu `openMenu` opened with this key, once.
    pub fn pickedIn(ui: *Ui, key: []const u8) ?u32 {
        return ui.takePicked(menuId(ui, key));
    }

    /// Whether the menu with this key is open (`openMenu`, `contextMenu`).
    pub fn menuOpen(ui: *Ui, key: []const u8) bool {
        return ui.menus.open == menuId(ui, key);
    }

    fn menuId(ui: *const Ui, key: []const u8) Id {
        return id_mod.of(ui.scopeId(), key) ^ 0x6d65_6e75_0000_0002;
    }

    /// What was picked in the menu opened for the widget `id`, once.
    pub fn takePicked(ui: *Ui, id: Id) ?u32 {
        const p = ui.menus.picked orelse return null;
        if (p.of != id or ui.took != .none or ui.click_len > 0) return null;
        ui.menus.picked = null;
        ui.caused(.click, p.at);
        return p.id;
    }

    // ── files ────────────────────────────────────────────────────────────────────────────────

    /// Opens the desktop's own window for choosing files, or where to save, in front of this one. What was chosen comes
    /// out of `chosenIn` with the same key, in a later build: the view goes on meanwhile. There is one at a time: with
    /// one open this does nothing. Needs `zui.run`, or `run.FileWindow` in an app with its own loop. See files.zig.
    pub fn chooseFiles(ui: *Ui, key: []const u8, ask: files_mod.Ask) void {
        ui.files.put(ui.gpa, filesId(ui, key), ask);
        ui.needs = true;
    }

    /// What was chosen in the window that `chooseFiles` opened with this key, once. Ask in every build. The paths are
    /// good until the next `beginFrame`.
    pub fn chosenIn(ui: *Ui, key: []const u8) ?files_mod.Chosen {
        if (ui.files.state != .answered or ui.took != .none or ui.click_len > 0) return null;
        const chosen = ui.files.answerFor(filesId(ui, key)) orelse return null;
        ui.caused(.click, null);
        return chosen;
    }

    /// Whether the file window is open, or about to be: for a button that waits for it.
    pub fn choosing(ui: *const Ui) bool {
        return ui.files.busy();
    }

    fn filesId(ui: *const Ui, key: []const u8) Id {
        return id_mod.of(ui.scopeId(), key) ^ 0x6669_6c65_0000_0003;
    }

    /// What the view wants to have chosen, once: for the platform, after `endFrame` (`zui.run` does it). It stays as it
    /// is until `filesChosen`. Left lying, the view is told in the next build that it failed.
    pub fn takeFileAsk(ui: *Ui) ?*const files_mod.Ask {
        return ui.files.take();
    }

    /// The answer to what `takeFileAsk` gave, however late. The paths are copied.
    pub fn filesChosen(ui: *Ui, chosen: files_mod.Chosen) void {
        ui.files.bring(chosen);
        ui.needs = true;
    }

    // ── tips ─────────────────────────────────────────────────────────────────────────────────

    /// Words for the widget made just before this: they show when the pointer rests on it, and go when it leaves or
    /// something is pressed. For a button with only a symbol, or one whose shortcut is worth knowing.
    pub fn tip(ui: *Ui, words: []const u8) void {
        menu_mod.tip(ui, words);
    }

    /// The tip to show now, for the platform, after `endFrame`. Good until the next `beginFrame`.
    pub fn tipNow(ui: *const Ui) ?menu_mod.Tip {
        const s = &ui.menus.tip;
        return if (s.out) .{ .words = s.words.items, .by = s.by } else null;
    }

    /// A menu the view wants open, once: for the platform, after `endFrame`. It is the platform's then: it shows
    /// it, tells it what the person does, and gives its result to `menuEnded` before it destroys it.
    pub fn takeMenu(ui: *Ui) ?*menu_mod.Open {
        const o = ui.menus.wish orelse return null;
        ui.menus.wish = null;
        return o;
    }

    /// The menu from `takeMenu` is over, at `at` (as `inputAt`).
    pub fn menuEnded(ui: *Ui, o: *const menu_mod.Open, at: ?u64) void {
        if (ui.menus.open == o.of) ui.menus.open = null;
        if (o.result) |r| if (r == .picked) {
            ui.menus.picked = .{ .of = o.of, .id = r.picked, .at = at };
        };
        ui.needs = true;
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
        const want = std.hash.Wyhash.hash(0, visible_label);
        var found: ?Node = null;
        for (ui.states.items) |*st| {
            const h = st.hit orelse continue;
            if (h.role != role or h.label_hash != want) continue;
            if (found != null) return null;
            found = ui.node(st.id, h);
        }
        return found;
    }

    /// The choice labelled `choice` of the one segmented control labelled `group` in the frame on
    /// screen; null when there is no such control or choice, or more than one.
    pub fn findChoice(ui: *const Ui, group: []const u8, choice: []const u8) ?Node {
        const g = ui.find(.segmented, group) orelse return null;
        const want = std.hash.Wyhash.hash(0, choice);
        var found: ?Node = null;
        for (ui.states.items) |*st| {
            const h = st.hit orelse continue;
            if (h.role != .segment or h.group != g.id or h.label_hash != want) continue;
            if (found != null) return null;
            found = ui.node(st.id, h);
        }
        return found;
    }

    /// The picked choice of the one segmented control labelled `group` in the frame on screen; null
    /// when nothing is picked (or there is no such control).
    pub fn selectedChoice(ui: *const Ui, group: []const u8) ?Node {
        const g = ui.find(.segmented, group) orelse return null;
        for (ui.states.items) |*st| {
            const h = st.hit orelse continue;
            if (h.role == .segment and h.group == g.id and h.checked) return ui.node(st.id, h);
        }
        return null;
    }

    /// The widget with keyboard focus, as the frame on screen shows it.
    pub fn focused(ui: *const Ui) ?Node {
        const f = ui.focus orelse return null;
        return ui.node(f, ui.shown(f) orelse return null);
    }

    /// The widget the pointer holds pressed, as the frame on screen shows it.
    pub fn held(ui: *const Ui) ?Node {
        const a = ui.active orelse return null;
        return ui.node(a, ui.shown(a) orelse return null);
    }

    fn node(ui: *const Ui, id: Id, h: Hit) Node {
        const r = ui.holds().on(id, h.enabled);
        return .{
            .id = id,
            .role = h.role,
            .rect = h.rect,
            .enabled = h.enabled,
            .focused = ui.focus == id,
            .hovered = r.hovered,
            // A slider is held wherever the pointer is.
            .pressed = r.held or (h.role == .slider and ui.active == id),
            .checked = h.role == .toggle and h.checked,
            .selected = h.role == .segment and h.checked,
            .group = h.group,
            .tab_stop = h.focusable and h.tab_stop,
            .value = h.value,
            .fraction = h.fraction,
            .visible = shownPart(h.rect, h.clip, ui.shown_scale),
        };
    }
};

/// Whether widgets of `role` have a hover and press that fade.
fn feels(role: Role) bool {
    return switch (role) {
        .button, .toggle, .segment, .dropdown => true,
        // A slider stays lit off its rail while it is held: it sees to that itself.
        .handle, .text, .segmented, .slider, .scroll, .menu_area, .item, .progress, .keys => false,
    };
}

/// The part of `rect` inside `clip` (device pixels at `scale`), in logical pixels.
fn shownPart(rect: draw.Rect, clip: draw.DeviceRect, scale: draw.Scale) draw.Rect {
    const c: draw.Rect = .fromCorners(scale.fromDevice(clip.x0), scale.fromDevice(clip.y0), scale.fromDevice(clip.x1), scale.fromDevice(clip.y1));
    return rect.intersect(c);
}

/// Whether the device pixel under the logical point (x, y) at `scale` is inside `clip`: the
/// pixels a clip lets through are exactly the ones its snapped device rectangle covers.
fn visible(clip: draw.DeviceRect, scale: draw.Scale, x: f32, y: f32) bool {
    const px = draw.geom.toInt(@floatCast(@floor(scale.device(x))));
    const py = draw.geom.toInt(@floatCast(@floor(scale.device(y))));
    return px >= clip.x0 and px < clip.x1 and py >= clip.y0 and py < clip.y1;
}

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
