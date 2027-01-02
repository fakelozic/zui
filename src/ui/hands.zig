//! What the person does: the pointer, the keys and typed text, matched against the frame on screen, and what waits until a view
//! takes it. Clicks, drags and typing come out in the order they came. See `Ui`, "Input".

const meter = @import("metrics");
const std = @import("std");
const Ui = @import("ui.zig").Ui;
const types = @import("types.zig");
const state_mod = @import("state.zig");
const id_mod = @import("id.zig");
const event_mod = @import("event.zig");
const feel_mod = @import("feel.zig");
const menu_mod = @import("menu.zig");
const focus_mod = @import("focus.zig");
const modal_mod = @import("modal.zig");

const Id = id_mod.Id;
const Event = event_mod.Event;
const Role = types.Role;

/// A click waiting to be taken, and when it happened (null: nobody said).
pub const Click = struct { id: Id, at: ?u64, serial: u64 };
/// What kind of thing a build took.
pub const Taken = enum { none, click, drag, typing };

/// The wheel turned over the area `id`, or (null) it was pressed there.
pub const Turn = struct { id: Id, at: ?u64, what: ?event_mod.Scroll };

/// One movement of the hand that scrolls: a swipe, or clicks of the wheel that follow each other. All of it is for the area it
/// began in, also when its content brings another area under the pointer.
pub const Scrolling = struct {
    id: Id,
    /// Where the pointer was when it began.
    from: event_mod.Point,
    /// When it last went on, or when what it set going last moved.
    last: u64,
    /// Fingers lie on the touchpad, across and down: however long they rest, it goes on until they are lifted.
    held: [2]bool = .{ false, false },
    /// The fingers were lifted since: the next swipe is a new one, however soon it comes.
    lifted: bool = false,

    /// After this the next click or swipe is a new movement, and goes to what is under the pointer then. Longer than the pause
    /// between two swipes down one page, shorter than it takes to look at what came and decide.
    const pause = 500 * std.time.ns_per_ms;
    /// How far the pointer may go meanwhile, logical pixels. The hand that turns a wheel pushes the mouse a little.
    const slack = 10;

    /// Only fingers hold, each way by itself, until they are lifted.
    fn hold(s: *Scrolling, w: event_mod.Scroll) void {
        for (&s.held, [2]f32{ w.dx, w.dy }, w.lifted) |*h, d, up| h.* = !up and (h.* or (w.fingers and d != 0));
        s.lifted = (w.lifted[0] or w.lifted[1]) and !s.held[0] and !s.held[1];
    }

    fn goesOn(s: Scrolling, x: f32, y: f32, at: u64) bool {
        return @max(@abs(x - s.from.x), @abs(y - s.from.y)) <= slack and (s.held[0] or s.held[1] or at -| s.last <= pause);
    }
};

/// Takes one event of the pointer, the keys or the window (`Ui.inputAt`). Returns whether it changed anything a frame would show.
pub fn take(ui: *Ui, ev: Event, at: ?u64) bool {
    const timer = meter.start();
    defer meter.finish(.input, timer);
    const before = ui.needs;
    const before_holds = ui.holds();
    ui.needs = false;
    switch (ev) {
        .pointer_move => |pt| {
            movePointer(ui, pt);
            menu_mod.stirTip(ui, .moved, at);
            if (ui.drags.move(pt.x, pt.y, at)) ui.needs = true;
        },
        .pointer_press => |pr| {
            ui.scrolling = null;
            movePointer(ui, .{ .x = pr.x, .y = pr.y });
            menu_mod.stirTip(ui, .acted, at);
            if (pr.button == .left) press(ui, pr.x, pr.y, at);
            if (pr.button == .middle and ui.clip.middle and ui.active == null and !modal_mod.early(ui, at)) if (hitTest(ui, pr.x, pr.y)) |id| {
                if (state_mod.shown(ui, id)) |st| if (st.role == .text and st.enabled and st.drags) {
                    ui.focus = id;
                    ui.focus_visible = false;
                    ui.clip.press = .{ .of = id, .at = .{ pr.x, pr.y } };
                    ui.needs = true;
                };
            };
            if (pr.button == .right) if (topmost(ui, pr.x, pr.y, .menu_area)) |id| {
                ui.menus.second = .{ .of = id, .x = pr.x, .y = pr.y, .at = at };
                ui.needs = true;
            };
        },
        .pointer_release => |pr| {
            if (pr.button == .left) if (ui.active) |a| {
                // A text target is pressed to focus it, not clicked.
                if (!ui.drags.release(pr.x, pr.y, at) and hitTest(ui, pr.x, pr.y) == a and !isText(ui, a) and state_mod.shown(ui, a).?.role != .keys) addClick(ui, a, at);
                ui.active = null;
                ui.needs = true;
            };
            movePointer(ui, .{ .x = pr.x, .y = pr.y });
        },
        .pointer_leave => {
            // A held press stays: its release (or a cancel) still comes.
            ui.pointer = null;
            ui.scrolling = null;
            rehover(ui);
        },
        .pointer_cancel => {
            ui.pointer = null;
            ui.scrolling = null;
            if (ui.active != null) letPressGo(ui, at);
            rehover(ui);
        },
        .scroll => |w| if (ui.pointer) |pt| {
            menu_mod.stirTip(ui, .acted, at);
            if (scrolledBy(ui, pt, w, at orelse ui.info.now)) |id| addTurn(ui, id, w, at);
        },
        .key => |k| {
            if (k.down) menu_mod.stirTip(ui, .acted, at);
            onKey(ui, k, at);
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
    if (at) |t| react(ui, before_holds, t);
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
        for (ui.states.items) |*st| if (st.id == id) if (st.hit) |h| if (h.enabled and state_mod.feels(h.role)) {
            st.feel.update(after.on(id, true), timing, at);
        };
    }
}

fn movePointer(ui: *Ui, pt: event_mod.Point) void {
    ui.pointer = pt;
    rehover(ui);
}

/// Finds what is under the pointer: it moved, or what lies under it did.
pub fn rehover(ui: *Ui) void {
    const now = if (ui.pointer) |pt| hitTest(ui, pt.x, pt.y) else null;
    if (now != ui.hot) {
        ui.hot = now;
        ui.needs = true;
    }
}

/// The press that is held is over, and nothing comes of it.
fn letPressGo(ui: *Ui, at: ?u64) void {
    ui.drags.cancel(at);
    ui.active = null;
    ui.needs = true;
}

fn press(ui: *Ui, x: f32, y: f32, at: ?u64) void {
    if (modal_mod.early(ui, at)) return;
    if (topmost(ui, x, y, .scroll)) |id| addTurn(ui, id, null, at);
    // One is held still: its release got lost, or there are two mice. What was held hears that it is over, or it would go on by itself.
    if (ui.active != null) letPressGo(ui, at);
    const hit = hitTest(ui, x, y) orelse return;
    const st = state_mod.shown(ui, hit) orelse return;
    // A disabled widget takes the press (nothing behind it gets it) but does nothing.
    if (!st.enabled) return;
    if (st.at_press) {
        ui.focus = hit;
        ui.focus_visible = false;
        return addClick(ui, hit, at);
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
    if (k.down and (k.key == .enter or k.key == .space) and modal_mod.early(ui, at)) return;
    // A text target with focus takes its editing keys, and Space is its text, not a press.
    if (focus_mod.focusedText(ui)) |t| switch (k.key) {
        .enter, .escape, .backspace, .delete, .left, .right, .up, .down, .home, .end, .page_up, .page_down, .select_all, .copy, .cut, .paste, .undo, .redo => {
            if (k.down and ui.typing.addKey(t, k, ui.drags.last_click, at)) ui.needs = true;
            // Escape still lets go of a press.
            if (k.key != .escape) return;
        },
        .space => return,
        .tab, .other => {},
    };
    if (focus_mod.focusedKeys(ui)) |f| switch (k.key) {
        .left, .right, .up, .down, .home, .end, .page_up, .page_down, .enter, .space => if (!k.mods.alt and !k.mods.super) {
            if (!k.down) return;
            if (!ui.focus_visible) ui.needs = true;
            ui.focus_visible = true;
            if (ui.typing.addKey(f, k, ui.drags.last_click, at)) ui.needs = true;
            return;
        },
        else => {},
    };
    if (focus_mod.focusedSlider(ui)) |s| switch (k.key) {
        .left, .right, .up, .down, .home, .end => return if (k.down and plain and !k.mods.shift) slideKey(ui, s, k, at),
        // There is nothing to press on it.
        .enter, .space => return,
        else => {},
    };
    switch (k.key) {
        .tab => if (k.down and plain) {
            focus_mod.moveFocus(ui, !k.mods.shift);
            ui.armed = null;
            ui.focus_visible = true;
            ui.needs = true;
        },
        .enter => if (k.down and !k.repeat and plain) {
            if (focus_mod.focusedEnabled(ui)) |f| {
                addClick(ui, f, at);
                ui.focus_visible = true;
                ui.needs = true;
            }
        },
        .space => if (k.down) {
            if (k.repeat or !plain) return;
            if (focus_mod.focusedEnabled(ui)) |f| {
                ui.armed = f;
                ui.focus_visible = true;
                ui.needs = true;
            }
        } else if (ui.armed) |a| {
            if (focus_mod.focusedEnabled(ui) == a) addClick(ui, a, at);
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
        .left, .right, .home, .end => if (k.down and plain and !k.mods.shift) focus_mod.moveChoice(ui, k.key, at),
        // They open a dropdown: its choices are above and below each other.
        .up, .down => if (k.down and !k.repeat and plain and !k.mods.shift) if (focus_mod.focusedEnabled(ui)) |f| {
            if (state_mod.shown(ui, f).?.role != .dropdown) return;
            addClick(ui, f, at);
            ui.focus_visible = true;
            ui.needs = true;
        },
        .page_up, .page_down, .backspace, .delete, .select_all, .copy, .cut, .paste, .undo, .redo, .other => {},
    }
}

/// See `Ui.inputText`.
pub fn inputText(ui: *Ui, bytes: []const u8, at: ?u64) bool {
    const t = focus_mod.focusedText(ui) orelse return false;
    if (!insertable(bytes)) return false;
    if (!ui.typing.addText(t, bytes, ui.drags.last_click, at)) return false;
    ui.needs = true;
    return true;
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

/// See `Ui.takePasted`.
pub fn takePasted(ui: *Ui, id: Id) ?[]const u8 {
    if (ui.took == .click) return null;
    const words = ui.clip.pastedInto(id) orelse return null;
    caused(ui, .typing, null);
    return words;
}

/// See `Ui.middlePress`.
pub fn middlePress(ui: *Ui, id: Id) ?[2]f32 {
    const at = ui.clip.press orelse return null;
    // One wish at a time, and after what was typed before it.
    if (at.of != id or ui.clip.wants != .nothing or ui.took == .click) return null;
    ui.clip.press = null;
    caused(ui, .typing, null);
    return at.at;
}

/// See `Ui.letGo`.
pub fn letGo(ui: *Ui, id: Id) void {
    if (ui.sliding) |s| if (s.id == id) {
        ui.sliding = null;
    };
    ui.drags.drop(id);
    ui.typing.drop(id);
}

/// Whether `id` is something typed into, in the frame on screen.
pub fn isText(ui: *const Ui, id: Id) bool {
    const st = state_mod.shown(ui, id) orelse return false;
    return st.role == .text;
}

/// The topmost widget at (x, y) in the frame on screen (left and top edges in), counting only
/// the part of each that its clips left visible: the device pixel under the point must be one
/// the frame could paint it in.
fn hitTest(ui: *const Ui, x: f32, y: f32) ?Id {
    return topmost(ui, x, y, null);
}

/// The topmost of the areas of one role (`.scroll`, `.menu_area`), or of everything else.
fn topmost(ui: *const Ui, x: f32, y: f32, areas: ?Role) ?Id {
    return topmostBelow(ui, x, y, areas, std.math.maxInt(u32));
}

/// The topmost of those that were built before `order`.
fn topmostBelow(ui: *const Ui, x: f32, y: f32, areas: ?Role, order: u32) ?Id {
    var best: ?Id = null;
    var top: u32 = 0;
    const low = modal_mod.floor(ui);
    for (ui.states.items) |*st| {
        const h = st.hit orelse continue;
        if (h.order >= order or !isAt(ui, h, x, y, areas, low)) continue;
        if (best == null or h.order > top) {
            best = h.of orelse st.id;
            top = h.order;
        }
    }
    return best;
}

/// Whether `h` can be had at (x, y): there, in sight, of the role asked for, and not behind something modal.
fn isAt(ui: *const Ui, h: state_mod.Hit, x: f32, y: f32, areas: ?Role, low: u32) bool {
    if (h.role == .progress or (h.order < low and (h.order >= ui.kept or h.focusable))) return false;
    if ((if (h.role == .scroll or h.role == .menu_area) h.role else null) != areas) return false;
    return h.rect.contains(x, y) and state_mod.visible(h.clip, ui.shown_scale, x, y);
}

/// The area `w` is for: the one this movement of the hand began in, as long as it is still there. Otherwise a new one begins, in the topmost
/// under the pointer that can go that way. Where none can it is the topmost. So a page goes on when a list on it is at its end, but never in
/// the middle of a movement.
fn scrolledBy(ui: *Ui, pt: event_mod.Point, w: event_mod.Scroll, at: u64) ?Id {
    if (ui.scrolling) |*s| if (s.goesOn(pt.x, pt.y, at)) if (state_mod.shown(ui, s.id)) |h| if (h.enabled and isAt(ui, h, pt.x, pt.y, .scroll, modal_mod.floor(ui)) and (!s.lifted or h.ways.take(w))) {
        s.last = at;
        s.hold(w);
        return s.id;
    };
    ui.scrolling = null;
    var id = topmost(ui, pt.x, pt.y, .scroll) orelse return null;
    var under: ?Id = id;
    while (under) |it| {
        const h = state_mod.shown(ui, it).?;
        // One that is off takes the turn and does nothing.
        if (!h.enabled) return null;
        if (h.ways.take(w)) id = it;
        if (h.ways.take(w) or !h.ways.hands_on) break;
        under = topmostBelow(ui, pt.x, pt.y, .scroll, h.order);
    }
    ui.scrolling = .{ .id = id, .from = pt, .last = at };
    ui.scrolling.?.hold(w);
    return id;
}

/// Keeps a turn of the wheel (or a press) for the scroll area `id`.
fn addTurn(ui: *Ui, id: Id, what: ?event_mod.Scroll, at: ?u64) void {
    if (!(state_mod.shown(ui, id) orelse return).enabled) return;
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

/// See `Ui.nextTurn`.
pub fn nextTurn(ui: *Ui, id: Id) ?Turn {
    for (ui.turns[0..ui.turn_len], 0..) |t, i| if (t.id == id) {
        ui.turn_len -= 1;
        @memmove(ui.turns[i..ui.turn_len], ui.turns[i + 1 ..][0 .. ui.turn_len - i]);
        return t;
    };
    return null;
}

/// Keeps a click of `id` until a build takes it.
pub fn addClick(ui: *Ui, id: Id, at: ?u64) void {
    ui.needs = true;
    if (ui.click_len == types.max_pending) return;
    ui.drags.last_click += 1;
    ui.clicks[ui.click_len] = .{ .id = id, .at = at, .serial = ui.drags.last_click };
    ui.click_len += 1;
}

/// Whether a drag waits longest. By the order of arrival: times may be equal or missing.
pub fn dragFirst(ui: *const Ui) bool {
    return ui.drags.waiting() and (ui.click_len == 0 or ui.drags.queue[0].after_click < ui.clicks[0].serial);
}

/// The same for typing and clicks. Typing and drags need no order between them.
pub fn typingFirst(ui: *const Ui) bool {
    return ui.typing.waiting() and (ui.click_len == 0 or ui.typing.firstAfterClick() < ui.clicks[0].serial);
}

/// Takes the click of `id` if it is the one that has waited longest, and asks for another
/// frame: the app's state has probably changed, and widgets built before this one (a count
/// above its button) show it only then. The next click waiting, this widget's or another's, is
/// taken in that frame, so the app sees clicks in the order they were made.
pub fn takeClick(ui: *Ui, id: Id) bool {
    if (ui.click_len == 0 or ui.clicks[0].id != id or ui.took != .none or dragFirst(ui) or typingFirst(ui)) return false;
    caused(ui, .click, ui.clicks[0].at);
    ui.click_len -= 1;
    @memmove(ui.clicks[0..ui.click_len], ui.clicks[1..][0..ui.click_len]);
    return true;
}

/// This build took an event that happened at `at`: what the app changes now, it changes because
/// of it, in this build or (above the widget) in the next.
pub fn caused(ui: *Ui, kind: Taken, at: ?u64) void {
    ui.cause = at;
    ui.took = kind;
    ui.needs = true;
}

/// The clicks of `id` that wait are gone.
pub fn dropClicks(ui: *Ui, id: Id) void {
    var kept: usize = 0;
    for (ui.clicks[0..ui.click_len]) |c| if (c.id != id) {
        ui.clicks[kept] = c;
        kept += 1;
    };
    ui.click_len = kept;
}

/// Text a text target can insert: UTF-8 with no C0 or C1 control character and no DEL.
fn insertable(bytes: []const u8) bool {
    const view = std.unicode.Utf8View.init(bytes) catch return false;
    var it = view.iterator();
    while (it.nextCodepoint()) |c| if (c < 0x20 or (c >= 0x7f and c <= 0x9f)) return false;
    return true;
}
