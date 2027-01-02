//! What an app says to a `Ui` and hears from it: how things are sized and placed, what a widget is, what a frame gives. Only data:
//! nothing here knows `Ui`, so a widget can take its types from here.

const builtin = @import("builtin");
const draw = @import("draw");
const text = @import("text");
const motion_mod = @import("motion");
const id_mod = @import("id.zig");
const theme_mod = @import("theme.zig");
const layout = @import("layout.zig");

const Id = id_mod.Id;
const Theme = theme_mod.Theme;
const Next = motion_mod.Next;

/// What a frame can fail with.
pub const Error = error{
    OutOfMemory,
    /// Two widgets in one frame have the same id: give one a `.key`, or put a loop's rows in
    /// `scope`s. `Ui.duplicate` names the label. Only with `Options.strict`; else none of them can be used, and the frame goes on.
    DuplicateId,
    /// Containers and scopes nest deeper than `max_depth`.
    TooDeep,
    /// An `end` without a container or scope to close, or a frame ended with one still open.
    Unbalanced,
    /// `endFrame` without `beginFrame`.
    NoFrame,
    /// `animate` got a target that isn't a finite number, or a track whose spring or tolerance
    /// can't be used. The track is left as it was. Only with `Options.strict`; else the frame goes on with the old target.
    BadMotion,
    /// A flexible region can't be laid out: a size that is not finite or out of order, a negative margin,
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
    /// A link in a text (`Ui.richText`), found by its words.
    link,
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
    /// A mistake of the view fails the frame: two widgets with one id, or something that is to move to what isn't a number. So it is
    /// seen while an app is written and tested. False, in every build that is handed out: the frame goes on, and `Ui.takeMistake` has it
    /// for the log. Nobody loses their work for it.
    strict: bool = builtin.mode == .debug or builtin.is_test,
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
    /// How much of it is seen, with all that is in it, 0 to 1: for a view that comes or goes. It takes its room and the pointer as before.
    opacity: f32 = 1,

    /// How children follow each other.
    pub const Dir = layout.Dir;
};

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
    /// How much of it is seen, with all that is in it, 0 to 1: for a view that comes or goes. It takes its room and the pointer as before.
    opacity: f32 = 1,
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
    /// How much of it is seen, with all that is in it, 0 to 1: for a view that comes or goes. It takes its room and the pointer as before.
    opacity: f32 = 1,
};
