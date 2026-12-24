//! The code on docs/concepts/ui.md, compiled and run: a keyed button whose label changes, a list
//! whose rows share a label, a row of the three kinds, and a round button an app draws itself.

const std = @import("std");
const testing = std.testing;
const root = @import("root.zig");

const Ui = root.Ui;
const Harness = root.testing.Harness;

const Player = struct { playing: bool = false };

// snippet: key
fn playerView(ui: *Ui, s: *Player) void {
    ui.column(.{ .pad = 16 });
    defer ui.end();
    // One button, two labels: the key keeps its id (and its focus) when the label changes.
    const words = if (s.playing) "Pause" else "Play";
    if (ui.button(words, .{ .key = "play" })) s.playing = !s.playing;
}
// end-snippet

const Inbox = struct {
    ids: [3]u32 = .{ 17, 42, 99 },
    removed: ?u32 = null,
};

// snippet: scope
fn inboxView(ui: *Ui, s: *Inbox) void {
    ui.column(.{ .pad = 8, .gap = 4 });
    defer ui.end();
    for (s.ids) |message| {
        // Every row says "Remove": a scope per row, keyed by the message's own id, tells them apart.
        ui.scope(message);
        defer ui.end();
        ui.label("Message {d}", .{message});
        if (ui.button("Remove", .{ .kind = .plain })) s.removed = message;
    }
}
// end-snippet

// snippet: kinds
fn kindsView(ui: *Ui, _: *Player) void {
    ui.row(.{ .pad = 12, .gap = 8 });
    defer ui.end();
    _ = ui.button("Save", .{ .kind = .primary }); // the one main action
    _ = ui.button("Cancel", .{}); // .normal
    _ = ui.button("Help", .{ .kind = .plain }); // text only, until hovered
    _ = ui.button("Delete", .{ .enabled = false }); // shown, never activates or takes focus
}
// end-snippet

// snippet: own-renderer
/// A round button in an app that finds its own hits and draws with its own renderer.
const RoundButton = struct {
    id: root.Id,
    feel: root.Feel = .{},

    /// Draws it for a frame at `now`; returns whether it needs another.
    fn draw(b: *RoundButton, painter: anytype, holds: root.feel.Holds, now: u64) bool {
        const theme = &root.Theme.dark;
        b.feel.update(holds.on(b.id, true), .of(theme, true), now);
        const shown = b.feel.shown(now);
        const look = root.button.shade(theme.normal, shown);
        painter.circle(18 * (1 - 0.06 * shown.press), look.fill); // it sinks a little when held
        return b.feel.moving(now);
    }
};
// end-snippet

test "docs: a button drawn by the app fades, sinks when held, and goes quiet" {
    const ms = std.time.ns_per_ms;
    const Painter = struct {
        radius: f32 = 0,
        fill: @import("draw").Color = .transparent,

        fn circle(p: *@This(), radius: f32, fill: @import("draw").Color) void {
            p.* = .{ .radius = radius, .fill = fill };
        }
    };
    const c = root.Theme.dark.normal;
    var p: Painter = .{};
    var b: RoundButton = .{ .id = 7 };
    try testing.expect(!b.draw(&p, .{}, 0));
    try testing.expect(p.fill.eql(c.fill) and p.radius == 18);
    // The pointer comes on: it fades in, then asks for nothing more.
    try testing.expect(b.draw(&p, .{ .hot = 7 }, 10 * ms));
    try testing.expect(!b.draw(&p, .{ .hot = 7 }, 100 * ms));
    try testing.expect(p.fill.eql(c.hover));
    _ = b.draw(&p, .{ .hot = 7, .active = 7 }, 110 * ms);
    try testing.expect(p.fill.eql(c.pressed) and p.radius < 17);
    try testing.expect(b.draw(&p, .{ .hot = 7 }, 120 * ms));
    try testing.expect(!b.draw(&p, .{ .hot = 7 }, 260 * ms));
    try testing.expect(p.radius == 18);
}

test "docs: a keyed button keeps its focus when its label changes" {
    var h: Harness = undefined;
    try h.init(testing.allocator, .{});
    defer h.deinit();
    var s: Player = .{};
    _ = try h.settle(playerView, &s);
    h.tap(.tab, .{});
    h.tap(.enter, .{});
    _ = try h.settle(playerView, &s);
    try testing.expect(s.playing);
    try testing.expect((try h.button("Pause")).focused);
}

test "docs: each row's Remove removes its own message" {
    var h: Harness = undefined;
    try h.init(testing.allocator, .{});
    defer h.deinit();
    var s: Inbox = .{};
    _ = try h.settle(inboxView, &s);
    // Tab twice: the second row's button.
    h.tap(.tab, .{});
    h.tap(.tab, .{});
    h.tap(.enter, .{});
    _ = try h.settle(inboxView, &s);
    try testing.expectEqual(@as(?u32, 42), s.removed);
}

test "docs: Tab skips the disabled button" {
    var h: Harness = undefined;
    try h.init(testing.allocator, .{ .size = .{ 360, 64 } });
    defer h.deinit();
    var s: Player = .{};
    _ = try h.settle(kindsView, &s);
    for ([_][]const u8{ "Save", "Cancel", "Help", "Save" }) |want| {
        h.tap(.tab, .{});
        _ = try h.settle(kindsView, &s);
        try testing.expect((try h.button(want)).focused);
    }
}

const motion = @import("motion");

/// A card that comes in, and a badge that pops on it once it is there.
const Saved = struct {
    opened: ?u64 = null,
    badge: motion.Track = .{ .spring = .bouncy },
    drawn: [2]f32 = .{ 0, 0 },
};

const saved_card: motion.Part = .{ .length = motion.ms(240) };

fn savedView(ui: *Ui, s: *Saved) void {
    if (ui.button("Save", .{})) {
        s.opened = ui.eventTime();
        s.badge = .{ .spring = .bouncy };
    }
    const opened = s.opened orelse return;
    // shows: Ui.request Ui.follow Ui.time Part.end Track.to
    // snippet: part-then-spring
    const card = ui.progress(saved_card, opened);
    // The badge springs from the moment the card is there, whenever a frame finds that out.
    const pop_at = opened + saved_card.end();
    if (ui.time() < pop_at) {
        ui.request(.{ .at = pop_at });
    } else s.badge.to(1, pop_at) catch unreachable; // 1 is a number
    const badge = ui.follow(&s.badge).value;
    // end-snippet
    s.drawn = .{ card, badge };
}

test "docs: a spring that a sequence starts is the same however late the frame that starts it" {
    const ms = motion.ms;
    var want: ?[2]f32 = null;
    for ([_]u32{ 144, 60, 3 }) |hz| {
        var h: Harness = undefined;
        try h.init(testing.allocator, .{});
        defer h.deinit();
        var s: Saved = .{};
        var r: root.testing.Replay(Saved) = .{ .harness = &h, .state = &s, .view = savedView, .steps = &.{.{ .at = ms(5), .do = .{ .click = "Save" } }}, .schedule = .{ .hz = hz } };
        try r.run(ms(400));
        try testing.expect(s.drawn[0] == 1 and s.drawn[1] > 0.5);
        try testing.expectEqual(want orelse s.drawn, s.drawn);
        want = s.drawn;
        _ = try h.settle(savedView, &s);
        try testing.expectEqual([2]f32{ 1, 1 }, s.drawn);
    }
}

const Search = struct {
    query: [256]u8 = undefined,
    len: usize = 0,
    searched: u32 = 0,
};

// snippet: text-target
fn searchView(ui: *Ui, s: *Search) void {
    ui.column(.{ .pad = 16, .gap = 8 });
    defer ui.end();
    const box = ui.place(240, 32);
    const field = ui.textTarget("query", box); // a press or Tab focuses it
    while (ui.typed(field)) |t| switch (t) {
        .text => |words| if (s.len + words.len <= s.query.len) {
            @memcpy(s.query[s.len..][0..words.len], words);
            s.len += words.len;
        },
        .key => |k| switch (k.key) {
            .backspace => while (s.len > 0) { // one code point; a real field erases a grapheme
                s.len -= 1;
                if (s.query[s.len] & 0xc0 != 0x80) break;
            },
            .enter => s.searched += 1,
            else => {},
        },
    };
    ui.label("{s}{s}", .{ s.query[0..s.len], if (field.focused) "|" else "" }); // a caret, for now
    if (ui.button("Search", .{})) s.searched += 1;
}
// end-snippet

test "docs: a search box takes a click, typing, Backspace and Enter" {
    var h: Harness = undefined;
    try h.init(testing.allocator, .{});
    defer h.deinit();
    var s: Search = .{};
    _ = try h.settle(searchView, &s);
    const c = (try h.textTarget("query")).center();
    h.move(c[0], c[1]);
    h.press(c[0], c[1]);
    h.release(c[0], c[1]);
    _ = h.typeText("café");
    h.tap(.backspace, .{});
    _ = h.typeText("e!");
    h.tap(.enter, .{});
    _ = try h.settle(searchView, &s);
    try testing.expectEqualStrings("cafe!", s.query[0..s.len]);
    try testing.expectEqual(@as(u32, 1), s.searched);
}

// snippet: theme
/// The person's own choice first, then the desktop's: dark or light, and more contrast, each by itself.
const Look = struct {
    choice: ?bool = null,
    desktop_light: bool = false,
    desktop_strong: bool = false,

    fn theme(l: Look) *const root.Theme {
        return .of(.{ .light = l.choice orelse l.desktop_light, .strong = l.desktop_strong });
    }
};

fn themed(ui: *Ui, look: *const Look) void {
    ui.setTheme(look.theme()); // the next frame is drawn whole in it; nothing happens while it is the same
    ui.column(.{ .pad = 16 });
    defer ui.end();
    ui.heading("Settings");
}
// end-snippet

test "the docs' example: a view that follows how the desktop looks" {
    var look: Look = .{};
    var h: root.testing.Harness = undefined;
    try h.init(testing.allocator, .{});
    defer h.deinit();
    _ = try h.settle(themed, &look);
    look.desktop_strong = true;
    for ([_]?bool{ null, true, false }) |choice| {
        look.choice = choice;
        h.ui.refresh();
        _ = try h.settle(themed, &look);
        try testing.expectEqual(look.theme().background.pixel(), h.pixel(0, 0));
        try testing.expect(h.ui.theme.focus_width == 3 and !h.ui.needsFrame());
    }
}
