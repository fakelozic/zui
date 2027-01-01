//! notes: what an app asks, says and shows while it works. Two pages behind tabs; a note that is thrown away can be taken
//! back from a short message, and throwing all of them away is asked first; the backup shows how far it is. The window has a
//! bar of its own, the same on every desktop.
//!
//! `zig build examples` builds it into zig-out/bin/notes. See docs/concepts/asking-and-telling.md.

const std = @import("std");
const zui = @import("zui");
const parts = zui.parts;

/// Less memory in every thread (see `zui.os.signal_stack_size`).
pub const std_options: std.Options = .{ .signal_stack_size = zui.os.signal_stack_size };

const names = [_][]const u8{ "Shopping list", "Ideas for the garden", "Call the dentist", "Books to read" };

/// What the app keeps.
pub const State = struct {
    page: usize = 0,
    there: [names.len]bool = @splat(true),
    /// The one that was thrown away last.
    last: ?usize = null,
    asking: bool = false,
    said: parts.Toast = .{},
    /// When the backup began, and whether it still looks for what is new.
    began: ?u64 = null,
    /// The window was to close during it.
    leaving: bool = false,
};

/// Opens the window; returns when it is closed.
pub fn main(init: std.process.Init) !void {
    var state: State = .{};
    try zui.run(init, State, &state, .{
        .app_id = "io.github.fakelozic.notes",
        .title = "Notes",
        .size = .{ 480, 400 },
        .min_size = .{ 320, 300 },
        .bar = parts.windowBar,
        .view = view,
        .may_close = mayClose,
    });
}

// snippet: view
const pages = [_]zui.ui.Choice{ .{ .label = "Notes" }, .{ .label = "Backup" } };

/// The window: its page, and over that what it says or asks.
pub fn view(ui: *zui.Ui, s: *State) void {
    {
        ui.flex(.{ .w = .grow, .pad = 20, .gap = 12 });
        defer ui.end();
        _ = ui.tabs("Pages", &s.page, &pages, .{});
        if (s.page == 0) notes(ui, s) else backup(ui, s);
    }
    // Last, as they lie over the page.
    if (parts.toast(ui, &s.said)) if (s.last) |i| {
        s.there[i] = true;
    };
    if (s.asking) switch (parts.dialog(ui, "Delete all notes?", .{
        .words = "They are deleted from this computer and from the backup. This can't be undone.",
        .yes = "Delete all",
        .loses = true,
    })) {
        .none => {},
        .no => s.asking = false,
        .yes => {
            s.there = @splat(false);
            s.asking = false;
            s.said.hide(ui);
        },
    };
    if (s.leaving) stopAndClose(ui, s);
}

fn notes(ui: *zui.Ui, s: *State) void {
    ui.flex(.{ .w = .grow, .lines = true });
    for (names, 0..) |name, i| {
        if (!s.there[i]) continue;
        ui.scope(i);
        defer ui.end();
        parts.setting(ui, name, .{ .narrow = 0 });
        defer ui.end();
        // It can be taken back, so it isn't asked.
        if (ui.button("Delete", .{})) {
            s.there[i] = false;
            s.last = i;
            s.said.say(ui, "Note deleted", .{ .button = "Undo" });
        }
    }
    ui.end();
    const any = std.mem.findScalar(bool, &s.there, true) != null;
    if (ui.button("Delete all…", .{ .enabled = any })) s.asking = true;
}
// end-snippet

/// How long the backup has been going on.
fn seconds(ui: *const zui.Ui, s: *const State) ?f32 {
    return @as(f32, @floatFromInt(ui.time() -| (s.began orelse return null))) / std.time.ns_per_s;
}

// snippet: close
/// Not while a backup runs: `view` asks then, and closes the window itself.
fn mayClose(s: *State) bool {
    s.leaving = s.began != null;
    return !s.leaving;
}

fn stopAndClose(ui: *zui.Ui, s: *State) void {
    const over = if (seconds(ui, s)) |gone| gone >= 8 else true;
    switch (if (over) .yes else parts.dialog(ui, "Stop the backup?", .{ .words = "What was copied so far is kept.", .yes = "Stop and close", .no = "Go on" })) {
        .none => return,
        .no => {},
        .yes => {
            s.began = null;
            ui.askWindow(.close);
        },
    }
    s.leaving = false;
}
// end-snippet

// snippet: backup
fn backup(ui: *zui.Ui, s: *State) void {
    const gone = seconds(ui, s) orelse {
        ui.paragraph("Last backup: yesterday.", .{});
        if (ui.button("Back up now", .{ .kind = .primary })) s.began = ui.eventTime();
        return;
    };
    if (gone < 2) {
        ui.label("Looking for what is new…", .{});
        return ui.progressBar("Backup", null, .{});
    }
    const done = @min((gone - 2) / 6, 1);
    if (done < 1) {
        ui.label("Copying: {d:.0}%", .{@floor(done * 100)});
        ui.request(.frame); // here the clock does the work; a real one asks for a frame when there is news
        return ui.progressBar("Backup", done, .{});
    }
    ui.label("All is backed up.", .{});
    if (ui.button("Back up again", .{})) s.began = ui.eventTime();
}
// end-snippet

const testing = std.testing;
const Harness = zui.ui.testing.Harness;
const ms = std.time.ns_per_ms;

fn left(s: *const State) usize {
    return std.mem.countScalar(bool, &s.there, true);
}

/// The button "Delete" of the topmost note.
fn deleteFirst(h: *Harness) void {
    h.move(430, 103);
    h.press(430, 103);
    h.release(430, 103);
}

test "the window asks before it closes in the middle of a backup, and only then" {
    var h: Harness = undefined;
    try h.init(testing.allocator, .{ .size = .{ 480, 400 } });
    defer h.deinit();
    var s: State = .{};
    try testing.expect(mayClose(&s));
    s.began = h.now;
    for ([_][]const u8{ "Go on", "Stop and close" }, [_]bool{ false, true }) |answer, closes| {
        try testing.expect(!mayClose(&s));
        try h.calm(view, &s);
        h.advance(400 * ms);
        try h.click(answer);
        _ = try h.frame(view, &s);
        try testing.expectEqual(closes, h.ui.takeWindowAsk() != null);
        try testing.expectEqual(closes, mayClose(&s));
        s.leaving = false;
    }
    // Done meanwhile: nothing to ask.
    s.began = h.now;
    try testing.expect(!mayClose(&s));
    h.advance(9000 * ms);
    _ = try h.frame(view, &s);
    try testing.expect(h.ui.takeWindowAsk() != null and mayClose(&s));
}

test "a note is gone at once and comes back with Undo; all of them only after the question" {
    var h: Harness = undefined;
    try h.init(testing.allocator, .{ .size = .{ 480, 400 } });
    defer h.deinit();
    var s: State = .{};
    try h.calm(view, &s);
    deleteFirst(&h);
    try h.calm(view, &s);
    try testing.expectEqual(3, left(&s));
    try h.click("Undo");
    try h.calm(view, &s);
    try testing.expectEqual(4, left(&s));
    for ([_][]const u8{ "Cancel", "Delete all" }, [_]usize{ 4, 0 }) |answer, want| {
        try h.click("Delete all…");
        try h.calm(view, &s);
        h.advance(400 * ms);
        try h.click(answer);
        try h.calm(view, &s);
        try testing.expectEqual(want, left(&s));
    }
}

test "the backup looks, copies and is done, and rests then" {
    var h: Harness = undefined;
    try h.init(testing.allocator, .{ .size = .{ 480, 400 } });
    defer h.deinit();
    var s: State = .{};
    try h.calm(view, &s);
    try h.clickChoice("Pages", "Backup");
    try h.calm(view, &s);
    try h.click("Back up now");
    _ = try h.frame(view, &s);
    _ = try h.frame(view, &s);
    try testing.expectEqual(-1, h.ui.find(.progress, "Backup").?.value);
    h.advance(5000 * ms);
    _ = try h.frame(view, &s);
    try testing.expectApproxEqAbs(0.5, h.ui.find(.progress, "Backup").?.value, 0.01);
    h.advance(3000 * ms);
    try h.calm(view, &s);
    try testing.expect(!h.ui.needsFrame());
}

/// The window as `zui.run` draws it, with its bar.
fn whole(ui: *zui.Ui, s: *State) void {
    ui.setWindow(.{ .title = "Notes" });
    parts.windowBar(ui);
    view(ui, s);
}

test "how the window looks with its bar, with the mouse on a button, and while it asks" {
    for ([_]zui.ui.Theme{ .dark, .light }, [_][]const u8{ "dark", "light" }) |theme, name| for ([_]bool{ false, true }) |asks| {
        var h: Harness = undefined;
        try h.init(testing.allocator, .{ .size = .{ 480, 436 }, .theme = theme, .scale = .whole(2) });
        defer h.deinit();
        var s: State = .{ .asking = asks };
        try h.calm(whole, &s);
        h.move(430, 18);
        try h.calm(whole, &s);
        var buf: [64]u8 = undefined;
        try h.expectGolden(try std.fmt.bufPrint(&buf, "example-notes-{s}-bar{s}-2x", .{ name, if (asks) "-asks" else "" }));
    };
}

test "how it looks when it says, asks and works" {
    for ([_]zui.ui.Theme{ .dark, .light }, [_][]const u8{ "dark", "light" }) |theme, name| for ([_][]const u8{ "says", "asks", "works" }, 0..) |what, i| {
        var h: Harness = undefined;
        try h.init(testing.allocator, .{ .size = .{ 480, 400 }, .theme = theme, .scale = .whole(2) });
        defer h.deinit();
        var s: State = .{};
        try h.calm(view, &s);
        switch (i) {
            0 => {
                deleteFirst(&h);
                try h.calm(view, &s);
                h.move(200, 250);
            },
            1 => {
                h.tap(.tab, .{}); // with the keyboard, so its ring shows
                s.asking = true;
            },
            else => {
                s.page = 1;
                s.began = h.now;
                _ = try h.frame(view, &s);
                h.advance(5600 * ms);
            },
        }
        if (i < 2) try h.calm(view, &s) else {
            _ = try h.frame(view, &s);
            h.advance(200 * ms);
            _ = try h.frame(view, &s);
        }
        var buf: [64]u8 = undefined;
        try h.expectGolden(try std.fmt.bufPrint(&buf, "example-notes-{s}-{s}-2x", .{ name, what }));
    };
}
