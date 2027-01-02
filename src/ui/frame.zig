//! The beginning and the end of a frame: what changed, where each widget can be reached, and what is over with the widgets that are gone.

const meter = @import("metrics");
const draw = @import("draw");
const motion_mod = @import("motion");
const Ui = @import("ui.zig").Ui;
const types = @import("types.zig");
const id_mod = @import("id.zig");
const menu_mod = @import("menu.zig");
const hands_mod = @import("hands.zig");
const focus_mod = @import("focus.zig");
const modal_mod = @import("modal.zig");
const state_mod = @import("state.zig");

const Next = motion_mod.Next;
const Error = types.Error;
const FrameInfo = types.FrameInfo;
const Output = types.Output;

/// See `Ui.beginFrame`.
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
    ui.shared = false;
    ui.places.reset();
    ui.list.reset();
    ui.marks.clearRetainingCapacity();
    ui.region.reset();
    if (ui.fonts.others) |o| o.again.store(0, .monotonic);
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

/// See `Ui.endFrame`.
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
    if (ui.fonts.others) |o| {
        // Letters are still looked for. And once there are others than before, boxes may have become letters just as wide.
        const again = o.again.load(.monotonic);
        if (again != 0) ui.request(.{ .at = again });
        const number = o.numbered();
        if (ui.others_number != number) {
            if (ui.others_number != 0) ui.invalidate();
            ui.others_number = number;
        }
    }
    var change: draw.Change = .{ .region = .{}, .todo = .{} };
    // A frame that failed is never shown, so nothing glides from it.
    if (ui.glides and ui.err == null) ui.glide.mark(&ui.list, ui.info.scale, fading or ui.asked == .frame, now);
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
        if (hands_mod.dragFirst(ui)) {
            const id = ui.drags.queue[0].id;
            // In the middle of the drag: it ends here, and the next build may ask.
            if (ui.drags.skip(id)) {
                if (ui.active == id) ui.active = null;
                ui.needs = true;
            }
        } else if (hands_mod.typingFirst(ui)) {
            ui.typing.drop(ui.typing.first().?);
        } else if (ui.click_len > 0) hands_mod.dropClicks(ui, ui.clicks[0].id);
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

    state_mod.stopShared(ui);

    // Each widget's clip, from the clip commands drawn before it, as replay meets them.
    clipMarks(ui, .whole(buffer[0], buffer[1]));

    modal_mod.changeFronts(ui, frame);
    const refocus = focus_mod.nextFocus(ui, frame);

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
            hands_mod.dropClicks(ui, st.id);
            ui.letGo(st.id);
            if (st.seen + types.keep_frames < frame) {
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
                .ways = st.ways,
                .of = st.of,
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
    hands_mod.rehover(ui);
    return .{ .list = &ui.list, .damage = change.region, .change = change, .animating = ui.animating, .next = next };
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
        // A fully clipped control has no state_mod.visible focus target. Pointer capture is
        // independent, so an ongoing drag can still travel outside this clip.
        const hidden = st.rect.snap(ui.info.scale).meet(st.clip).isEmpty();
        if (st.focusable and hidden) st.focusable = false;
        // One of its other places shows.
        if (st.of) |id| if (!hidden) for (ui.states.items) |*main| if (main.id == id) {
            main.focusable = main.enabled;
        };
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
