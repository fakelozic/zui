//! files: a list whose rows change places while you use it. New files come in above, and the list can be turned round.
//! A click always gets the file you saw under the pointer, the picked file stays picked, and what you look at stays
//! where it is.
//!
//! `zig build examples` builds it into zig-out/bin/files; run it inside a Wayland session (`ZUI_THEME=light`
//! for the light theme). See docs/concepts/scrolling.md, "Rows that change places".

const std = @import("std");
const zui = @import("zui");

/// Less memory in every thread (see `zui.os.signal_stack_size`).
pub const std_options: std.Options = .{ .signal_stack_size = zui.os.signal_stack_size };

const row_height = 28;
const most = 1000;

/// A file by its number, which stays the same wherever its row is.
const File = struct { id: u32 };

/// The files in the order they are shown, which one is picked, and how far the list is scrolled.
pub const State = struct {
    files: [most]File = undefined,
    len: usize = 0,
    newest: u32 = 0,
    picked: ?u32 = null,
    list: zui.ui.Scroll = .{},

    /// The newest `count` files.
    pub fn init(count: u32) State {
        var s: State = .{};
        for (0..count) |_| s.add();
        return s;
    }

    /// A new file comes in above the others.
    pub fn add(s: *State) void {
        if (s.len == most) s.len -= 1;
        std.mem.copyBackwards(File, s.files[1 .. s.len + 1], s.files[0..s.len]);
        s.newest += 1;
        s.files[0] = .{ .id = s.newest };
        s.len += 1;
        // What is in sight stays there.
        s.list.shift(row_height);
    }

    /// The oldest first, or the newest again.
    pub fn turn(s: *State) void {
        std.mem.reverse(File, s.files[0..s.len]);
    }
};

/// Opens the window; returns when it is closed.
pub fn main(init: std.process.Init) !void {
    var state: State = .init(200);
    try zui.run(init, State, &state, .{
        .app_id = "io.github.fakelozic.files",
        .title = "Files",
        .size = .{ 360, 480 },
        .view = view,
    });
}

/// Two buttons, and the files in what is left of the window.
pub fn view(ui: *zui.Ui, s: *State) void {
    ui.column(.{ .pad = 16, .gap = 10 });
    defer ui.end();
    {
        ui.row(.{ .gap = 8 });
        defer ui.end();
        if (ui.button("A new file", .{})) s.add();
        if (ui.button("Turn round", .{})) s.turn();
    }
    const top = ui.place(ui.available(), 0).y;
    rows(ui, s, .{ .y = top, .w = @floatFromInt(ui.info.size[0]), .h = @as(f32, @floatFromInt(ui.info.size[1])) - top }) catch |e| ui.fail(e);
}

// snippet: files
fn rows(ui: *zui.Ui, s: *State, box: zui.draw.Rect) !void {
    const all = row_height * @as(f32, @floatFromInt(s.len));
    s.list.limit(all - box.h);
    ui.scrollArea("files", box, .{ .down = &s.list });
    const seen = s.list.rows(row_height, s.len, box.h);
    const files = s.files[seen.first..seen.end];
    try ui.list.pushClip(box);

    // Each row is known by its file, never by its place: a press belongs to what was under it on the screen.
    for (files, 0..) |f, i| {
        ui.scope(f.id);
        defer ui.end();
        const row = ui.handle("row", .{ .y = box.y + seen.top + row_height * @as(f32, @floatFromInt(i)), .w = box.w, .h = row_height });
        while (ui.dragged(row)) |d| if (d.phase == .grab) {
            s.picked = f.id; // the file, not the row
        };
    }
    for (files, 0..) |f, i| {
        const y = box.y + seen.top + row_height * @as(f32, @floatFromInt(i));
        try ui.list.element(f.id); // moved, it is only drawn again where it was and is
        if (s.picked == f.id) try ui.list.box(.{ .x = 8, .y = y, .w = box.w - 28, .h = row_height }, .{ .radius = 6, .fill = ui.theme.track.fill }, null);
        var buf: [32]u8 = undefined;
        const words = std.fmt.bufPrint(&buf, "File {d}.txt", .{f.id}) catch unreachable; // 32 bytes hold it
        _ = try zui.text.render.addText(&ui.list, ui.fonts, .{ .face = ui.faces.body, .size = 14 }, 16, y + 5, ui.theme.text, words, null);
    }
    try ui.list.popClip();
    ui.scrollBar("bar", box, &s.list, all, .{});
}
// end-snippet

const testing = std.testing;
const Harness = zui.ui.testing.Harness;

fn start(h: *Harness, s: *State) !zui.draw.Rect {
    try h.init(testing.allocator, .{ .size = .{ 360, 480 }, .motion = false });
    _ = try h.settle(view, s);
    return (try h.scrollArea("files")).rect;
}

test "a press gets the file that was under it, though another came in above before the next picture" {
    var h: Harness = undefined;
    var s: State = .init(200);
    const box = try start(&h, &s);
    defer h.deinit();
    const y = box.y + 3 * row_height + 5;
    const under = s.files[3].id;
    h.press(100, y);
    h.release(100, y);
    s.add();
    try testing.expect(s.files[3].id != under);
    _ = try h.settle(view, &s);
    try testing.expectEqual(under, s.picked.?);

    // All of them at once, in the other order: the row of that file is far out of sight now, and nothing else is picked.
    const other = s.files[6].id;
    h.press(100, box.y + 6 * row_height + 5);
    s.turn();
    _ = try h.settle(view, &s);
    try testing.expect(s.picked.? != other and s.picked.? == under);
}

test "what is in sight stays where it is when files come in above, and at the very start the new ones show" {
    var h: Harness = undefined;
    var s: State = .init(200);
    const box = try start(&h, &s);
    defer h.deinit();
    s.add();
    h.ui.refresh();
    _ = try h.settle(view, &s);
    try testing.expectEqual(@as(f32, 0), s.list.offset);

    h.move(100, box.y + 100);
    h.wheel(5);
    _ = try h.settle(view, &s);
    const first = s.list.rows(row_height, s.len, box.h);
    const file = s.files[first.first].id;
    const before = try testing.allocator.dupe(u32, h.pixels);
    defer testing.allocator.free(before);
    for (0..7) |_| s.add();
    h.ui.refresh();
    _ = try h.settle(view, &s);
    const then = s.list.rows(row_height, s.len, box.h);
    try testing.expectEqual(file, s.files[then.first].id);
    try testing.expectEqual(first.top, then.top);
    // To the pixel, but for the bar at the right.
    for (0..480) |row| try testing.expectEqualSlices(u32, before[row * 360 ..][0..340], h.pixels[row * 360 ..][0..340]);
}
