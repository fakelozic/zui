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

const std = @import("std");
const draw = @import("draw");
const text = @import("text");
const motion_mod = @import("motion");
const types = @import("types.zig");
const state_mod = @import("state.zig");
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
const scroll_mod = @import("scroll.zig");
const window_buttons_mod = @import("window_buttons.zig");
const window_mod = @import("window.zig");
const drag_mod = @import("drag.zig");
const menu_mod = @import("menu.zig");
const mistakes_mod = @import("mistakes.zig");
const files_mod = @import("files.zig");
const typing_mod = @import("typing.zig");
const flex_mod = @import("flex.zig");
const hands_mod = @import("hands.zig");
const modal_mod = @import("modal.zig");
const frame_mod = @import("frame.zig");
const flow_mod = @import("flow.zig");
const image_mod = @import("image.zig");
const words_mod = @import("words.zig");
const rich_mod = @import("rich.zig");
const query_mod = @import("query.zig");
const slider_model = @import("slider_model.zig");

const Id = id_mod.Id;
const Theme = theme_mod.Theme;
const Event = event_mod.Event;
const Next = motion_mod.Next;
const Error = types.Error;
const Role = types.Role;
const Options = types.Options;
const FrameInfo = types.FrameInfo;
const Output = types.Output;
const Flex = types.Flex;
const Leaf = types.Leaf;
const Image = types.Image;
const Area = types.Area;
const ModalOptions = types.ModalOptions;
const Modal = types.Modal;
const Container = types.Container;
const ColumnAt = types.ColumnAt;
const Node = types.Node;
const WidgetState = state_mod.WidgetState;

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
    places: state_mod.Places = .{},

    /// The frame being built, or the last one built.
    frame_no: u64 = 0,
    /// The last frame that succeeded: what its widgets showed (`WidgetState.hit`) is what input
    /// is matched against.
    shown_frame: u64 = 0,
    building: bool = false,
    info: FrameInfo = .{ .size = .{ 0, 0 }, .now = 0 },
    next_order: u32 = 0,
    stack: [types.max_depth]flow_mod.Open = undefined,
    depth: u32 = 0,
    /// Opens past `types.max_depth`, so their `end`s still balance.
    overflow: u32 = 0,
    /// What `Fonts.othersNumber` was in the last frame.
    others_number: u32 = 0,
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
    clicks: [types.max_pending]hands_mod.Click = undefined,
    click_len: usize = 0,
    /// The drag of a handle, and what of it waits to be taken.
    drags: drag_mod.Drags = .{},
    /// What was typed into text targets and waits to be taken; a slider's keys too.
    typing: typing_mod.Queue = .{},
    /// The slider or scroll bar the pointer holds, from the build that took the press to the one that takes the end.
    sliding: ?struct { id: Id, gesture: slider_model.Gesture } = null,
    /// What the wheel and the touchpad did and no area has taken yet.
    turns: [8]hands_mod.Turn = undefined,
    turn_len: usize = 0,
    /// The swipe or the turning of the wheel that goes on, and whose it is.
    scrolling: ?hands_mod.Scrolling = null,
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
    fronts: [types.max_modals]modal_mod.Front = undefined,
    front_len: usize = 0,
    coming: [types.max_modals]modal_mod.Front = undefined,
    coming_len: usize = 0,
    /// What this build wants the keyboard on (`focusOn`).
    wanted: ?Id = null,
    /// When the event happened that this build (or the one it follows up) took.
    cause: ?u64 = null,
    /// Give each click its own build. Consecutive drag updates can be taken together.
    took: hands_mod.Taken = .none,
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
    /// Widgets in this build share an id (state.zig).
    shared: bool = false,
    /// A mistake of the view fails the frame (`Options.strict`).
    strict: bool,
    /// What is to be told of such mistakes (mistakes.zig).
    mistakes: mistakes_mod.Mistakes = .{},
    /// Each widget given its place this build, in draw order: `endFrame` finds their clips.
    marks: std.ArrayList(state_mod.Mark) = .empty,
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
            .strict = options.strict,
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
        return ui.mistakes.label[0..ui.mistakes.label_len];
    }

    /// A mistake of the view that the app's author has to know of, in words for the log: two widgets with one id, or something that was
    /// to move to what isn't a number. Each comes out once. `zui.run` writes them to the log; an app with a loop of its own asks
    /// after each `endFrame`, also one that failed.
    pub fn takeMistake(ui: *Ui) ?[]const u8 {
        return mistakes_mod.take(ui);
    }

    // ── input ────────────────────────────────────────────────────────────────────────────────

    /// Takes one input event that nobody timed: what it starts, starts with the next frame. Returns
    /// whether it changed anything a frame would show (also kept in `needsFrame`). A pause between two turns of the
    /// wheel isn't seen without their times: `inputAt` has them.
    pub fn input(ui: *Ui, ev: Event) bool {
        return hands_mod.take(ui, ev, null);
    }

    /// Takes one input event that happened at `at` (monotonic ns, the frames' clock, not later than
    /// the next frame's `now`). What it starts, starts then, so a late or missed frame changes
    /// nothing but itself. A drag needs this to know its speed.
    pub fn inputAt(ui: *Ui, ev: Event, at: u64) bool {
        return hands_mod.take(ui, ev, at);
    }

    /// Takes text the person typed, at `at` (monotonic ns, as `inputAt`) or untimed: `zui.run`
    /// passes on the seat's commits (`input.Seat.takeCommit`). It goes to the text target with
    /// focus in the frame on screen, to come out of `typed`. Returns whether it was taken: false
    /// with no text target focused, for text that isn't UTF-8 or holds a control character, and
    /// when `typing.Queue` is full (more than a frame's worth of typing waits).
    pub fn inputText(ui: *Ui, bytes: []const u8, at: ?u64) bool {
        return hands_mod.inputText(ui, bytes, at);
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
        return hands_mod.takePasted(ui, id);
    }

    /// Where in the text field `id` the middle button went down, in the window.
    pub fn middlePress(ui: *Ui, id: Id) ?[2]f32 {
        return hands_mod.middlePress(ui, id);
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
        const h = state_mod.shown(ui, ui.active orelse ui.hot orelse return false) orelse return false;
        return h.role == .text and h.enabled;
    }

    /// Whether the pointer is over a link (`richText`), or holds one: it looks like a hand there.
    pub fn overLink(ui: *const Ui) bool {
        const h = state_mod.shown(ui, ui.active orelse ui.hot orelse return false) orelse return false;
        return h.role == .link and h.enabled;
    }

    /// Lets go of `id`, a slider or something typed into: what waits for it goes.
    pub fn letGo(ui: *Ui, id: Id) void {
        hands_mod.letGo(ui, id);
    }

    /// The oldest thing the wheel did to the scroll area `id` (scroll.zig).
    pub fn nextTurn(ui: *Ui, id: Id) ?hands_mod.Turn {
        return hands_mod.nextTurn(ui, id);
    }

    /// Where the frame on screen shows widget `id`, if it does.
    pub fn shownAt(ui: *const Ui, id: Id) ?draw.Rect {
        return if (state_mod.shown(ui, id)) |h| h.rect else null;
    }

    // ── frames ───────────────────────────────────────────────────────────────────────────────

    /// Starts a frame. Every widget call until `endFrame` adds to it.
    pub fn beginFrame(ui: *Ui, info: FrameInfo) void {
        frame_mod.beginFrame(ui, info);
    }

    /// Ends the frame: its commands, what changed, and whether a fade still runs. The frame's
    /// first error, if any, is returned instead, and the next frame is drawn whole.
    ///
    /// A frame that fails is never shown, so input goes on finding what the last frame that
    /// succeeded showed: its widgets where they were, with their clips. Nothing it left out counts
    /// as gone, and nothing is given back: an action the view already took stays taken.
    pub fn endFrame(ui: *Ui) Error!Output {
        return frame_mod.endFrame(ui);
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

    /// `animate` for a value of several numbers, a colour or a rectangle: `tracks` is a `motion.Tracks` of `target`'s type, and each number
    /// turns round with the speed it has.
    ///
    /// ```zig
    /// const r = ui.animateAll(&row.place, slot); // place: motion.Tracks(draw.Rect)
    /// ```
    pub fn animateAll(ui: *Ui, tracks: anytype, target: @TypeOf(tracks.end())) @TypeOf(tracks.end()) {
        if (ui.motion) tracks.to(target, ui.eventTime()) catch ui.badMotion() else tracks.jump(target) catch ui.badMotion();
        ui.request(tracks.next(ui.info.now));
        return tracks.value(ui.info.now);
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

    /// When the round that runs in this frame began, for what comes round again every `every` ns since `origin`: give it to `progress` and to
    /// keyframes as their origin. It asks for a frame when the next one begins; in between, the parts ask. With reduced motion there is
    /// one round, and it is over.
    pub fn round(ui: *Ui, origin: u64, every: u64) u64 {
        if (!ui.motion) return origin;
        const began = motion_mod.round(origin, every, ui.info.now);
        if (every > 0) ui.request(.{ .at = began +| every });
        return began;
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
        mistakes_mod.badMotion(ui);
    }

    /// Makes `rect` something that can be dragged, known by `key` in the current scope: a press on
    /// it starts a drag that goes on wherever the pointer goes until the release. It draws nothing
    /// and takes no place in the layout (`place` does). Later ones are on top. Only the part the
    /// clips in force let show takes a press (`draw.List.pushClip`); a drag that began there goes on
    /// outside them. In a flexible region call this from `custom` once the box has a place.
    /// Take what happened to it with `dragged`.
    pub fn handle(ui: *Ui, key: []const u8, rect: draw.Rect) drag_mod.Handle {
        const st = ui.claim(id_mod.of(ui.scopeId(), key), .handle, key) orelse return .{ .id = 0, .held = false, .hovered = false };
        st.rect = rect;
        st.enabled = !st.shared;
        st.focusable = false;
        ui.drawn(st);
        const on = ui.holds().on(st.id, st.enabled);
        return .{ .id = st.id, .held = ui.active == st.id, .hovered = on.hovered };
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
        if (ui.took == .click or !(hands_mod.dragFirst(ui) or ui.drags.owes(h.id))) return null;
        const d = ui.drags.next(h.id) orelse return null;
        hands_mod.caused(ui, .drag, if (d.timed) d.at else null);
        return d;
    }

    /// Makes `rect` something typed into, known by `key` in the current scope: a press on it or Tab
    /// gives it focus, and then typing goes to it. It draws nothing and takes no place in the layout
    /// (`place` does); the app draws the text and, while `focused`, a caret. As for `handle`, only
    /// its visible part takes a press. In a flexible region call this from `custom` once the
    /// box has a place. Take what was typed with `typed`.
    pub fn textTarget(ui: *Ui, key: []const u8, rect: draw.Rect) typing_mod.Target {
        return areas_mod.target(ui, .text, key, rect);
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
        if (ui.took == .click or !hands_mod.typingFirst(ui)) return null;
        const got = ui.typing.next(t.id) orelse return null;
        hands_mod.caused(ui, .typing, got.at);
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
        flow_mod.column(ui, style);
    }

    /// Opens a row: children go one after the other, left to right. Close it with `end`. Inside a
    /// `flex`, it is a flexible row that fits its content, and shrinks it when its parent is narrower.
    pub fn row(ui: *Ui, style: Container) void {
        flow_mod.row(ui, style);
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
        flex_mod.flex(ui, style);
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
        flex_mod.custom(ui, leaf, ctx, paint);
    }

    /// A picture the app has, such as an icon from `zui.icon`. Its pixels must stay until the frame is painted, and its `id` say
    /// when they change. Without a size of its own it lies pixel on pixel, wherever its place is: made for `px(24)` pixels it is
    /// 24 wide, and as sharp as it was made.
    pub fn image(ui: *Ui, pixels: draw.canvas.Image, style: Image) void {
        image_mod.image(ui, pixels, style);
    }

    /// `logical` in pixels of the screen, whole: how big to make a picture that is to be so big.
    pub fn px(ui: *const Ui, logical: f32) u32 {
        return @trunc(@min(@max(@round(ui.info.scale.px(logical)), 0), 16384));
    }

    /// Where `picture` lies at about `x`, `y` with one of its pixels on each of the screen. It starts on a whole one, or each
    /// would be mixed from two.
    pub fn onPixels(ui: *const Ui, picture: draw.canvas.Image, x: f32, y: f32) draw.Rect {
        return image_mod.onPixels(ui, picture, x, y);
    }

    /// Wrapped text, formatted (`std.fmt`) like `label`: as many lines as it needs at its width,
    /// broken at spaces and explicit newlines. Empty lines keep their height. Shows up to 4096
    /// bytes in whole grapheme clusters and 256 lines. In a flexible
    /// region it grows to take the width its neighbours leave (never narrower than its widest
    /// word) and is wrapped once, at that width. Elsewhere it wraps at `available`.
    pub fn paragraph(ui: *Ui, comptime fmt: []const u8, args: anytype) void {
        rich_mod.plain(ui, .{ .face = ui.faces.body, .size = ui.theme.body.size }, ui.theme.text, fmt, args);
    }

    /// Like `paragraph`, in the theme's smaller and quieter letters: what explains something, and needn't be read.
    pub fn note(ui: *Ui, comptime fmt: []const u8, args: anytype) void {
        rich_mod.plain(ui, .{ .face = ui.faces.note, .size = ui.theme.note.size }, ui.theme.dim, fmt, args);
    }

    /// Like `paragraph`, in a style and colour of your own: a title that may need two lines. `line` is the one that is cut instead.
    pub fn lines(ui: *Ui, style: theme_mod.TextStyle, face: text.FaceId, color: draw.Color, words: []const u8) void {
        rich_mod.plain(ui, .{ .face = face, .size = style.size }, color, "{s}", .{words});
    }

    /// Wrapped text in several looks: a bold word, one in a colour, a link in the middle of a sentence. All of it breaks into lines as
    /// one text, which lie at the start, in the middle or at the end (`RichText.align`). Gives the number of the link
    /// that was used (`TextPiece.link`), once. Else it is like `paragraph`: as many bytes and lines, and it grows in a flexible
    /// region.
    ///
    /// ```zig
    /// if (ui.richText(&.{
    ///     .{ .words = "Nothing here yet. " },
    ///     .{ .words = "Add a folder", .link = 1 },
    ///     .{ .words = " to begin." },
    /// }, .{ .@"align" = .center }) != null) s.adding = true;
    /// ```
    pub fn richText(ui: *Ui, pieces: []const rich_mod.Piece, options: rich_mod.Options) ?u32 {
        return rich_mod.richText(ui, pieces, options);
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
        if (!flow_mod.push(ui)) return;
        const parent = ui.stack[ui.depth - 2];
        ui.stack[ui.depth - 1] = .{ .kind = .scope, .scope = id_mod.ofValue(parent.scope, key), .key = parent.key };
    }

    /// Opens a layer: a column as big as the window, over everything built before it. What is in it lies on top for the eye
    /// and for the pointer, and takes no room from the rest. Close it with `end`, and call it at the end of the view: what comes
    /// after it lies over it. Widgets in it have an id scope of their own, named `key`. Not inside a `flex`.
    pub fn layer(ui: *Ui, key: []const u8) void {
        flow_mod.layer(ui, key);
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
        flow_mod.columnAt(ui, key, rect, style);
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
        return modal_mod.modal(ui, key, options);
    }

    /// Puts the keyboard on the widget called `name` (its label or its key) in the current scope, when this frame is done: in the
    /// build in which a page or a dialog comes. Nothing happens if there is none, or if it can't have it.
    pub fn focusOn(ui: *Ui, name: []const u8) void {
        ui.wanted = id_mod.of(ui.scopeId(), name);
    }

    /// Closes the last `column`, `row`, `flex`, `layer` or `scope`. Closing the outermost `flex` sizes,
    /// places and draws its region.
    pub fn end(ui: *Ui) void {
        flow_mod.end(ui);
    }

    /// The innermost column, row, flexible box or custom box.
    pub fn container(ui: *Ui) *flow_mod.Open {
        var d = ui.depth;
        while (d > 1 and ui.stack[d - 1].kind == .scope) d -= 1;
        return &ui.stack[d - 1];
    }

    /// The width a new child of the innermost container may take. In a flexible region, nothing
    /// is sized yet: the width the region may take, an upper bound.
    pub fn available(ui: *Ui) f32 {
        const c = ui.container();
        if (c.kind == .flex) return ui.region.area.w;
        return flow_mod.peek(ui, c)[2];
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
        return flow_mod.advance(ui, c, @max(w, 0), @max(h, 0), true);
    }

    /// The paint key for the next child without an id: its parent's key and its place.
    pub fn placeKey(ui: *Ui) u64 {
        return flow_mod.childKey(ui, ui.container());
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
        words_mod.label(ui, fmt, args);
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
        words_mod.line(ui, style, face, color, words);
    }

    /// The state of the stateful widget `id` for this frame, made if new. Null without memory for it, and then the frame fails.
    ///
    /// Go on with the state's `id`: when another widget of this build has the same one, it isn't `id`. Then `shared` is true, no event
    /// comes, and the widget should look as if it can't be used.
    pub fn claim(ui: *Ui, id: Id, role: Role, visible_label: []const u8) ?*WidgetState {
        return state_mod.claim(ui, id, role, visible_label);
    }

    /// Notes that `st` (from `claim`) has its `rect` for this frame and is drawn from here on:
    /// input finds it only where the clip in force now (`draw.List.pushClip`) lets it show. A
    /// widget never marked `drawn` is hit anywhere in its `rect`. In a flexible region
    /// register hit areas from a `custom` paint callback, after placement.
    pub fn drawn(ui: *Ui, st: *const WidgetState) void {
        state_mod.drawn(ui, st);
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
        return menu_mod.menuButton(ui, words, items, options);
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
        return menu_mod.menuArea(ui, key, rect);
    }

    /// Opens a menu with a copy of `items`; what is picked comes out of `pickedIn` with the same key.
    pub fn openMenu(ui: *Ui, key: []const u8, at: menu_mod.At, items: []const menu_mod.Item) void {
        // Opened with the keyboard, below what has it: then the keyboard goes on in it.
        _ = menu_mod.open(ui, menu_mod.menuId(ui, key), at, items, at != .point and ui.focus_visible);
    }

    /// The id of the row that was picked in the menu `openMenu` opened with this key, once.
    pub fn pickedIn(ui: *Ui, key: []const u8) ?u32 {
        return ui.takePicked(menu_mod.menuId(ui, key));
    }

    /// Whether the menu with this key is open (`openMenu`, `contextMenu`).
    pub fn menuOpen(ui: *Ui, key: []const u8) bool {
        return ui.menus.open == menu_mod.menuId(ui, key);
    }

    /// What was picked in the menu opened for the widget `id`, once.
    pub fn takePicked(ui: *Ui, id: Id) ?u32 {
        return menu_mod.takePicked(ui, id);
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
        hands_mod.caused(ui, .click, null);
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
        return hands_mod.takeClick(ui, id);
    }

    // ── queries ──────────────────────────────────────────────────────────────────────────────

    /// The one widget of `role` labelled `visible_label` in the frame on screen; null when there
    /// is none, or more than one.
    pub fn find(ui: *const Ui, role: Role, visible_label: []const u8) ?Node {
        return query_mod.find(ui, role, visible_label);
    }

    /// The choice labelled `choice` of the one segmented control labelled `group` in the frame on
    /// screen; null when there is no such control or choice, or more than one.
    pub fn findChoice(ui: *const Ui, group: []const u8, choice: []const u8) ?Node {
        return query_mod.findChoice(ui, group, choice);
    }

    /// The picked choice of the one segmented control labelled `group` in the frame on screen; null
    /// when nothing is picked (or there is no such control).
    pub fn selectedChoice(ui: *const Ui, group: []const u8) ?Node {
        return query_mod.selectedChoice(ui, group);
    }

    /// The widget with keyboard focus, as the frame on screen shows it.
    pub fn focused(ui: *const Ui) ?Node {
        const f = ui.focus orelse return null;
        return query_mod.node(ui, f, state_mod.shown(ui, f) orelse return null);
    }

    /// The widget the pointer holds pressed, as the frame on screen shows it.
    pub fn held(ui: *const Ui) ?Node {
        const a = ui.active orelse return null;
        return query_mod.node(ui, a, state_mod.shown(ui, a) orelse return null);
    }
};
