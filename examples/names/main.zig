//! names: people and files from all over, in one list. The app's own font, Inter, has Latin, Greek and Cyrillic
//! letters; the others come from the desktop's fonts, bold where the text is bold. Type a part of a name to find it.
//!
//! `zig build examples` builds it into zig-out/bin/names; run it inside a Wayland session (`ZUI_THEME=light`
//! for the light theme). See docs/concepts/text.md, "Letters from other fonts".

const std = @import("std");
const zui = @import("zui");

/// Less memory in every thread (see `zui.os.signal_stack_size`).
pub const std_options: std.Options = .{ .signal_stack_size = zui.os.signal_stack_size };

const names = [_][]const u8{ "王小明 Wang Xiaoming", "山田花子 Yamada Hanako", "김민준 Kim Minjun", "สมชาย Somchai", "Αλέξανδρος Alexandros", "Юлия Yuliya", "Zoë Müller", "محمد أحمد Mohammed Ahmed", "נועה לוי Noa Levi", "प्रिया शर्मा Priya Sharma", "会议记录 2027.odt", "請求書(一月).pdf" };

/// What the app keeps: its fonts, and the line to search in.
pub const State = struct {
    gpa: std.mem.Allocator,
    fonts: zui.text.Fonts,
    search: zui.ui.TextField = .{},
    /// The first name found, shown bold.
    first: ?[]const u8 = null,
};

/// The search line and the names it finds.
pub fn view(ui: *zui.Ui, s: *State) void {
    ui.column(.{ .pad = 20, .gap = 10 });
    defer ui.end();
    _ = ui.textField("Search", &s.search, .{ .hint = "Search a name", .autofocus = true, .width = .grow });
    const question: zui.find.Question = .init(s.search.text());
    s.first = null;
    for (names) |name| {
        if (!question.fits(&.{name})) continue;
        if (s.first == null) {
            s.first = name;
            ui.heading(name);
        } else ui.label("{s}", .{name});
    }
    if (s.first == null) ui.label("Nobody by that name", .{});
}

/// Opens the window; returns when it is closed.
pub fn main(init: std.process.Init) !void {
    var state: State = .{ .gpa = init.gpa, .fonts = zui.ui.fonts.inter() };
    defer state.search.deinit(state.gpa);
    // The one line it takes. Nothing is looked for until a letter is missing.
    state.fonts.others = zui.text.desktop.others(.of(init.minimal.environ));
    try zui.run(init, State, &state, .{
        .app_id = "io.github.fakelozic.names",
        .title = "Names",
        .size = .{ 360, 420 },
        .view = view,
        .fonts = &state.fonts,
        .text = true,
    });
}

test "a name is found by a part of it, in any writing" {
    var s: State = .{ .gpa = std.testing.allocator, .fonts = zui.ui.fonts.inter() };
    defer s.search.deinit(s.gpa);
    var h: zui.ui.testing.Harness = undefined;
    try h.init(s.gpa, .{ .size = .{ 360, 420 }, .fonts = &s.fonts });
    defer h.deinit();
    _ = try h.settle(view, &s);
    for ([_][2][]const u8{ .{ "花子", names[1] }, .{ "юли", names[5] }, .{ "김", names[2] } }) |pair| {
        s.search.set(s.gpa, "");
        _ = h.typeText(pair[0]);
        _ = try h.settle(view, &s);
        try std.testing.expectEqualStrings(pair[1], s.first.?);
    }
}
