//! moves: how the parts of an app move. Cards come, go and change places; one opens into a page from where it lies, and is pulled
//! closed again by hand. Press anything while the rest still moves: nothing has to wait for an animation to be over.
//!
//! `zig build examples` builds it into zig-out/bin/moves. docs/concepts/motion.md walks through it.

const std = @import("std");
const zui = @import("zui");

const draw = zui.draw;
const motion = zui.motion;
const ms = motion.ms;

/// Less memory in every thread (see `zui.os.signal_stack_size`).
pub const std_options: std.Options = .{ .signal_stack_size = zui.os.signal_stack_size };

/// The window's size to start with.
pub const size: [2]u32 = .{ 420, 480 };
/// How many cards there can be.
pub const most = 6;

const names = [_][]const u8{ "Quiet rivers", "Blue rooms", "Northern lights", "Paper gardens", "Slow letters", "Golden hours", "Winter birds", "Open streets" };
const colors = [_]u24{ 0x5b7fa6, 0x7a9a7e, 0xb98a5e, 0x8f7aa8, 0xa86b6b, 0x5f9a9c };

/// One card. What moves is kept beside what it is.
pub const Card = struct {
    id: u32,
    /// When it was added: its words come a little later.
    added: u64,
    /// Where it is on its way to its place. Null until it has one.
    place: ?motion.Tracks(draw.Rect) = null,
    /// How much of it is there, 0 to 1.
    here: motion.Track = .{ .spring = .snappy },
    /// The mark at its left.
    mark: ?motion.Tracks(draw.Color) = null,
    color: u8,
    /// How bright the bar is that stands for its words.
    light: f32 = 0,
    leaving: bool = false,
};

/// Everything the window remembers.
pub const State = struct {
    cards: [most + 2]Card = undefined,
    len: usize = 0,
    made: u32 = 0,
    chance: std.Random.DefaultPrng = .init(1),
    /// The window's width when the cards were last placed.
    wide: u32 = 0,
    /// The card whose page is there, also while it goes.
    opened: ?u32 = null,
    /// How far the page is open, 0 to 1.
    open: motion.Track = .{ .spring = .smooth },
    /// How far it was open when it was taken hold of.
    held_from: f32 = 0,

    /// Some cards, there from the start.
    pub fn init() State {
        var s: State = .{};
        for (0..4) |_| {
            s.add(0);
            s.cards[s.len - 1].here.jump(1) catch unreachable; // 1 is a number
        }
        return s;
    }

    fn add(s: *State, now: u64) void {
        if (s.staying() == most or s.len == s.cards.len) return;
        s.cards[s.len] = .{ .id = s.made, .added = now, .color = @intCast(s.made % colors.len) };
        s.len += 1;
        s.made += 1;
    }

    /// How many aren't leaving.
    pub fn staying(s: *const State) usize {
        var n: usize = 0;
        for (s.cards[0..s.len]) |c| n += @intFromBool(!c.leaving);
        return n;
    }

    fn find(s: *State, id: u32) ?*Card {
        for (s.cards[0..s.len]) |*c| if (c.id == id) return c;
        return null;
    }
};

/// Opens the window; returns when it is closed.
pub fn main(init: std.process.Init) !void {
    var state: State = .init();
    try zui.run(init, State, &state, .{
        .app_id = "io.github.fakelozic.moves",
        .title = "Moves",
        .size = size,
        .min_size = .{ 320, 480 },
        .view = view,
    });
}

const pad = 16;
const high = 56;
const gap = 8;

/// The cards, and over them the page that is open.
pub fn view(ui: *zui.Ui, s: *State) void {
    list(ui, s);
    page(ui, s);
}

// shows: Ui.animateAll Tracks Ui.columnAt ColumnAt
// snippet: list
/// Every card glides to its place. One that leaves is kept until nothing of it is seen any more.
fn list(ui: *zui.Ui, s: *State) void {
    ui.column(.{ .pad = pad, .gap = 12 });
    defer ui.end();
    buttons(ui, s);

    const wide: f32 = @floatFromInt(ui.info.size[0]);
    var slot: draw.Rect = .{ .x = pad, .y = ui.place(0, 0).y, .w = wide - 2 * pad, .h = high };
    // While the window is resized the cards go with its edge, and don't glide after it.
    const resized = s.wide != ui.info.size[0];
    s.wide = ui.info.size[0];

    for (s.cards[0..s.len]) |*c| {
        if (c.place == null) c.place = motion.Tracks(draw.Rect).init(slot, .{ .tolerance = .pixels }) catch unreachable; // finite
        const place = &c.place.?;
        // The others close the gap at once: one that leaves has no slot.
        if (c.leaving) {
            card(ui, s, c, ui.animateAll(place, place.end()));
            continue;
        }
        if (resized) place.jump(slot) catch unreachable; // finite
        card(ui, s, c, ui.animateAll(place, slot));
        slot.y += high + gap;
    }

    var kept: usize = 0;
    for (s.cards[0..s.len]) |c| {
        if (c.leaving and c.here.target == 0 and c.here.sample(ui.time()).next == .rest) continue;
        s.cards[kept] = c;
        kept += 1;
    }
    s.len = kept;
}
// end-snippet

fn buttons(ui: *zui.Ui, s: *State) void {
    ui.row(.{ .gap = 8 });
    defer ui.end();
    if (ui.button("Add", .{ .kind = .primary, .enabled = s.staying() < most })) s.add(ui.eventTime());
    if (ui.button("Shuffle", .{})) s.chance.random().shuffle(Card, s.cards[0..s.len]);
}

/// A card that is `r` now, with all that is in it.
fn card(ui: *zui.Ui, s: *State, c: *Card, r: draw.Rect) void {
    const seen = motion.unit(ui.animate(&c.here, if (c.leaving) 0 else 1)); // a spring may pass its end
    ui.columnAt(c.id, r, .{ .opacity = seen });
    defer ui.end();
    const t = ui.theme;
    const p = ui.pressArea("card", r, .{ .enabled = !c.leaving });
    if (p.clicked) {
        s.opened = c.id;
        s.open.to(1, ui.eventTime()) catch unreachable; // 1 is a number
    }
    const look = zui.ui.button.shade(t.normal, p.shown);
    box(ui, "back", r, .{ .radius = 12, .exponent = t.exponent, .fill = look.fill, .border = .{ .width = 1, .color = look.border } }, .{ .dy = 1, .blur = 4, .color = look.shadow });
    if (p.ring) ui.focusRing(r, 12);

    ui.flex(.{ .dir = .row, .w = .grow, .h = .grow, .pad_x = 14, .gap = 12, .align_y = .center });
    defer ui.end();
    ui.custom(.{ .natural = .{ 16, 16 } }, c, mark);
    {
        ui.flex(.{ .w = .grow });
        defer ui.end();
        words(ui, c);
    }
    if (ui.button("Remove", .{ .kind = .plain, .enabled = !c.leaving })) c.leaving = true;
}

/// The colour too is on its way from one to the other.
fn mark(c: *Card, ui: *zui.Ui, area: zui.ui.Area) void {
    const target: draw.Color = .hex(colors[c.color]);
    if (c.mark == null) c.mark = motion.Tracks(draw.Color).init(target, .{}) catch unreachable; // finite
    box(ui, "dot", area.rect, .{ .radius = 8, .exponent = draw.circle_exponent, .fill = ui.animateAll(&c.mark.?, target) }, null);
}

// shows: Ui.round Ui.show Keyframes
// snippet: waiting
/// Long enough to see that something is being fetched.
pub const fetched = ms(1800);
/// Brighter, and back.
const breath: motion.Keyframes = motion.Keyframes.init(&.{
    .{ .at = 0, .value = 0.35 },
    .{ .at = ms(450), .value = 0.8, .curve = .ease_in_out },
    .{ .at = ms(900), .value = 0.35, .curve = .ease_in_out },
}) catch unreachable;

/// The card's words, or a bar that breathes until they are there.
fn words(ui: *zui.Ui, c: *Card) void {
    const there = c.added +| fetched;
    if (c.added == 0 or ui.time() >= there) return ui.label("{s}", .{names[c.id % names.len]});
    ui.request(.{ .at = there });
    c.light = if (ui.motion) ui.show(breath.sample(ui.round(c.added, breath.length()), ui.time())) else 0.5;
    ui.custom(.{ .natural = .{ 120, 10 } }, c, bar);
}

fn bar(c: *Card, ui: *zui.Ui, area: zui.ui.Area) void {
    box(ui, "bar", area.rect, .{ .radius = 5, .fill = ui.theme.dim.fade(c.light) }, null);
}
// end-snippet

// shows: Ui.modal Part.sample Track.throwTo mix
// snippet: page
/// The parts of the page, on the way from closed to open. The same way is gone back when it closes, by itself or under the hand.
const way = ms(400);
const grown: motion.Part = .{ .length = ms(360), .curve = .linear }; // the spring has the curve already
const filled: motion.Part = .{ .start = ms(160), .length = ms(240), .curve = .linear };

/// The page of a card: it grows out of the card, and goes back into it.
fn page(ui: *zui.Ui, s: *State) void {
    const c = s.find(s.opened orelse return) orelse return;
    // Closed, and back in its card: asked before it is built, so that it isn't there in the last picture.
    if (s.open.target == 0 and s.open.sample(ui.time()).next == .rest) {
        s.opened = null;
        return;
    }
    const m = ui.modal("page", .{});
    defer ui.end();
    if (m.left) s.open.to(0, ui.eventTime()) catch unreachable; // Escape
    const wide: f32 = @floatFromInt(ui.info.size[0]);
    const tall: f32 = @floatFromInt(ui.info.size[1]);

    // Pulled down by its upper edge it closes as far as the hand goes, and goes on with the hand's speed.
    const hold = ui.handle("pull", .{ .w = wide, .h = 64 });
    while (ui.dragged(hold)) |d| switch (d.phase) {
        .grab => {
            s.open.stop(ui.eventTime());
            s.held_from = s.open.value(ui.eventTime());
        },
        .move => s.open.jump(motion.unit(s.held_from - d.dy / tall)) catch unreachable, // finite
        .release => {
            const speed = -d.velocity[1] / tall;
            const close = speed < -0.5 or (speed < 0.5 and s.open.value(ui.eventTime()) < 0.5);
            s.open.throwTo(if (close) 0 else 1, speed, ui.eventTime()) catch unreachable; // finite
        },
        .cancel => s.open.to(1, ui.eventTime()) catch unreachable, // 1 is a number
    };

    const open = ui.follow(&s.open);
    // How far the page is open is the clock of its parts.
    const at: u64 = @round(motion.unit(open.value) * @as(f32, @floatFromInt(way)));
    const r = motion.mix(c.place.?.value(ui.time()), draw.Rect{ .w = wide, .h = tall }, grown.sample(0, at).value);
    const shown = filled.sample(0, at).value;
    box(ui, "sheet", r, .{ .radius = 12, .exponent = ui.theme.exponent, .fill = motion.mix(ui.theme.normal.fill, ui.theme.background, shown) }, .{ .dy = 6, .blur = 24, .color = .hexAlpha(0x000000, 0.35) });
    inside(ui, s, c, r, shown);
}
// end-snippet

/// What is on the page, which is `r` now and `shown` that much.
fn inside(ui: *zui.Ui, s: *State, c: *Card, r: draw.Rect, shown: f32) void {
    ui.columnAt("inside", r, .{ .pad = 20, .gap = 14, .clip = true, .opacity = shown });
    defer ui.end();
    _ = ui.place(0, 24);
    ui.heading(names[c.id % names.len]);
    ui.label("Pull the page down, or press Escape.", .{});
    ui.row(.{ .gap = 8 });
    defer ui.end();
    if (ui.button("Close", .{ .kind = .primary })) s.open.to(0, ui.eventTime()) catch unreachable; // 0 is a number
    if (ui.button("Other colour", .{})) c.color = @intCast((c.color + 1) % colors.len);
}

/// Something drawn on its own: zui redraws where it was and where it is.
fn box(ui: *zui.Ui, name: []const u8, rect: draw.Rect, style: draw.BoxStyle, shadow: ?draw.Shadow) void {
    ui.list.element(zui.ui.id.of(ui.scopeId(), name)) catch |e| return ui.fail(e);
    ui.list.box(rect, style, shadow) catch |e| ui.fail(e);
}

test {
    _ = @import("tests.zig");
}
