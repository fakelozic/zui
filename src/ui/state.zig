//! What `Ui` keeps of each widget between frames, by its id, and how the frame on screen shows it.

const std = @import("std");
const draw = @import("draw");
const Ui = @import("ui.zig").Ui;
const types = @import("types.zig");
const event_mod = @import("event.zig");
const id_mod = @import("id.zig");
const feel_mod = @import("feel.zig");
const anim_mod = @import("anim.zig");
const hands_mod = @import("hands.zig");
const mistakes = @import("mistakes.zig");

const Id = id_mod.Id;
const Role = types.Role;

/// Which ways a scroll area can still go: back, then on. Null for a way it doesn't scroll at all.
pub const Ways = struct {
    across: ?[2]bool = null,
    down: ?[2]bool = null,
    /// What it can't use may go to the area around it.
    hands_on: bool = true,

    /// Whether `w` moves it.
    pub fn take(ways: Ways, w: event_mod.Scroll) bool {
        const far = [2]f32{ if (w.notches[0] != 0) w.notches[0] else w.dx, if (w.notches[1] != 0) w.notches[1] else w.dy };
        // A hand that goes down goes a little across as well: the longer way counts.
        const main: usize = @intFromBool(@abs(far[1]) >= @abs(far[0]));
        if (far[main] == 0) return true;
        const on: usize = @intFromBool(far[main] > 0);
        const way = (if (main == 1) ways.down else ways.across) orelse {
            // A wheel that only turns down scrolls an area that only goes across. Fingers can go across themselves.
            return main == 1 and far[0] == 0 and !w.fingers and (ways.across orelse return false)[on];
        };
        return way[on];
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
    of: ?Id = null,
    ways: Ways = .{},
    value: f32 = 0,
    fraction: f32 = 0,
};

/// A clip that cuts nothing.
pub const everywhere: draw.DeviceRect = .{ .x0 = -(1 << 28), .y0 = -(1 << 28), .x1 = 1 << 28, .y1 = 1 << 28 };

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
    /// One more place of this widget, which has more than one: the pointer on it is on that. Set each build.
    of: ?Id = null,
    /// Where a scroll area can go from where it is. Set each build.
    ways: Ways = .{},
    /// A slider's value, and where its thumb is, 0 to 1. Set each build.
    value: f32 = 0,
    fraction: f32 = 0,
    /// A switch's knob, or a segmented control's selection, on its way to its place.
    slide: anim_mod.Anim = .{},
    /// The choice a segmented control's selection last headed for, or null for none.
    pick: ?u32 = null,
    /// This build made it, or it wasn't built in the one before: nothing slides into place.
    fresh: bool = true,
    /// Another widget has the same id, in this build or the last one. Nobody can say which of them an event was meant for, so none of
    /// them takes any: `endFrame` sees to that, and the widget draws itself as one that can't be used.
    shared: bool = false,
    /// How many more were claimed with this id in this build. One of those others has 1.
    twins: u32 = 0,
    /// Where the frame on screen shows it, or null when that frame doesn't.
    hit: ?Hit = null,
};

/// The others with an id get one of their own, from it, this and their number.
const twin_domain: u64 = 0x7477_696e_0000_0001;

/// A widget given its place this build, and the command it was drawn from: its clip is the one in
/// force there.
pub const Mark = struct { state: u32, cmd: u32 };

/// Finds a state by its id. A frame most often has its widgets in the order of the last one, and then this isn't asked. On
/// another page every widget is looked for: through all of the others that would take 25 million steps for
/// 5000 of them. So after a few it makes a table, which is good until the frame ends.
pub const Places = struct {
    /// Where a state is, plus one; 0 is empty. A power of two of them, at least half empty.
    slots: std.ArrayList(u32) = .empty,
    asked: u32 = 0,
    ready: bool = false,

    /// So many are looked for one by one, and so few always.
    const patience = 4;
    const few = 32;

    /// Frees its memory.
    pub fn deinit(p: *Places, gpa: std.mem.Allocator) void {
        p.slots.deinit(gpa);
    }
    /// For a new frame: the states have moved since the last one.
    pub fn reset(p: *Places) void {
        p.asked = 0;
        p.ready = false;
    }

    /// The place of `id` among `states`.
    pub fn find(p: *Places, gpa: std.mem.Allocator, states: []const WidgetState, id: Id) ?usize {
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
    pub fn added(p: *Places, gpa: std.mem.Allocator, states: []const WidgetState) void {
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

/// How the frame on screen shows widget `id`, if it does.
pub fn shown(ui: *const Ui, id: Id) ?Hit {
    for (ui.states.items) |*st| if (st.id == id) return st.hit;
    return null;
}

/// Whether another widget has this id as well.
pub fn isShared(ui: *const Ui, id: Id) bool {
    for (ui.states.items) |*st| if (st.id == id) return st.shared;
    return false;
}

/// See `Ui.claim`.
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
        ui.shared = true;
        mistakes.sameId(ui, id, visible_label, st.shared);
        if (!st.shared) {
            st.shared = true;
            // It was claimed as if it were alone: once more, with what is known now.
            ui.needs = true;
        }
        st.twins += 1;
        const own = id_mod.ofValue(id ^ twin_domain, st.twins);
        const twin = claim(ui, own, role, visible_label) orelse return null;
        twin.shared = true;
        twin.twins = 1;
        return twin;
    }
    // Whether it has a twin is known once that one is claimed. Until then it is as it was in the last build.
    st.shared = st.twins > 0 and st.seen + 1 == ui.frame_no;
    if (st.shared) ui.shared = true;
    st.twins = 0;
    // A widget not built last frame starts afresh: no fade from an old life.
    st.fresh = found == null or st.seen + 1 != ui.frame_no;
    if (st.fresh) {
        st.feel = .{};
        st.slide = .{};
        st.pick = null;
    }
    // A widget that doesn't say can be used, also when it couldn't in the last build (`stopShared`).
    st.enabled = true;
    st.checked = false;
    st.group = null;
    st.tab_stop = true;
    st.drags = false;
    st.at_press = false;
    st.of = null;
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

/// Ends what waits for widgets that share their id, and lets nothing new come to them. Before this build's focus is settled.
pub fn stopShared(ui: *Ui) void {
    if (!ui.shared) return;
    for (ui.states.items) |*st| if (st.shared and st.seen == ui.frame_no) {
        st.enabled = false;
        st.focusable = false;
        // The others are gone. The next build gives it back to the person.
        if (st.twins == 0) ui.needs = true;
        hands_mod.dropClicks(ui, st.id);
        ui.letGo(st.id);
        if (ui.clip.field == st.id) ui.clip.field = 0;
        if (ui.clip.press) |p| if (p.of == st.id) {
            ui.clip.press = null;
        };
        if (ui.menus.picked) |p| if (p.of == st.id) {
            ui.menus.picked = null;
        };
    };
}

/// See `Ui.drawn`.
pub fn drawn(ui: *Ui, st: *const WidgetState) void {
    // During recording neither the position nor the clip of this region is known.
    if (ui.region.recording) return ui.fail(error.BadLayout);
    ui.marks.append(ui.gpa, .{ .state = ui.indexOf(st), .cmd = @intCast(ui.list.commands.items.len) }) catch
        ui.fail(error.OutOfMemory);
}

/// Whether widgets of `role` have a hover and press that fade.
pub fn feels(role: Role) bool {
    return switch (role) {
        .button, .toggle, .segment, .dropdown, .link => true,
        // A slider stays lit off its rail while it is held: it sees to that itself.
        .handle, .text, .segmented, .slider, .scroll, .menu_area, .item, .progress, .keys => false,
    };
}

/// The part of `rect` inside `clip` (device pixels at `scale`), in logical pixels.
pub fn shownPart(rect: draw.Rect, clip: draw.DeviceRect, scale: draw.Scale) draw.Rect {
    const c: draw.Rect = .fromCorners(scale.fromDevice(clip.x0), scale.fromDevice(clip.y0), scale.fromDevice(clip.x1), scale.fromDevice(clip.y1));
    return rect.intersect(c);
}

/// Whether the device pixel under the logical point (x, y) at `scale` is inside `clip`: the
/// pixels a clip lets through are exactly the ones its snapped device rectangle covers.
pub fn visible(clip: draw.DeviceRect, scale: draw.Scale, x: f32, y: f32) bool {
    const px = draw.geom.toInt(@floatCast(@floor(scale.device(x))));
    const py = draw.geom.toInt(@floatCast(@floor(scale.device(y))));
    return px >= clip.x0 and px < clip.x1 and py >= clip.y0 and py < clip.y1;
}
