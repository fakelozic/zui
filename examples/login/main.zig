//! login: a name and a password. The password is dots, and the eye at its end shows the letters. Turn Caps Lock on, try to
//! copy the password, press the eye and then Enter. The right password here is "zui".
//!
//! `zig build examples` builds it into zig-out/bin/login; run it inside a Wayland session. Its tests drive the same
//! view headless (docs/concepts/text-field.md).

const std = @import("std");
const zui = @import("zui");

/// Less memory in every thread (see `zui.os.signal_stack_size`).
pub const std_options: std.Options = .{ .signal_stack_size = zui.os.signal_stack_size };

// snippet: login
/// What the app keeps.
pub const State = struct {
    gpa: std.mem.Allocator,
    name: zui.ui.TextField = .{},
    password: zui.ui.TextField = .{},
    answer: enum { none, wrong, right } = .none,

    /// Gives the lines' memory back; the password's is wiped.
    pub fn deinit(s: *State) void {
        s.name.deinit(s.gpa);
        s.password.deinit(s.gpa);
    }
};

/// The two lines and the button.
pub fn view(ui: *zui.Ui, s: *State) void {
    ui.column(.{ .pad = 20, .gap = 10 });
    defer ui.end();
    _ = ui.textField("Name", &s.name, .{ .hint = "Name", .width = .grow });
    const password = ui.textField("Password", &s.password, .{ .secret = .{}, .hint = "Password", .width = .grow });
    if (password.changed) s.answer = .none;
    if (ui.button("Log in", .{ .kind = .primary }) or password.entered()) {
        s.answer = if (std.mem.eql(u8, s.password.text(), "zui")) .right else .wrong;
        // Nobody needs it any longer.
        if (s.answer == .right) s.password.set(s.gpa, "");
    }
    switch (s.answer) {
        .none => {},
        .wrong => ui.label("Wrong password", .{}),
        .right => ui.label("Welcome", .{}),
    }
}
// end-snippet

/// Opens the window; returns when it is closed.
pub fn main(init: std.process.Init) !void {
    var state: State = .{ .gpa = init.gpa };
    defer state.deinit();
    try zui.run(init, State, &state, .{
        .app_id = "io.github.fakelozic.login",
        .title = "Log in",
        .size = .{ 320, 220 },
        .min_size = .{ 200, 160 },
        .view = view,
        .text = true, // typing and the clipboard
    });
}

const testing = std.testing;
const Harness = zui.ui.testing.Harness;

test "a wrong password says so until the next letter, and the right one is wiped" {
    var h: Harness = undefined;
    try h.init(testing.allocator, .{ .size = .{ 320, 220 } });
    defer h.deinit();
    var s: State = .{ .gpa = testing.allocator };
    defer s.deinit();
    _ = try h.settle(view, &s);
    h.clickNode(try h.textTarget("Password"));
    _ = h.typeText("zu");
    h.tap(.enter, .{});
    _ = try h.settle(view, &s);
    try testing.expectEqual(.wrong, s.answer);
    _ = h.typeText("i");
    _ = try h.settle(view, &s);
    try testing.expectEqual(.none, s.answer);
    try h.click("Log in");
    _ = try h.settle(view, &s);
    try testing.expectEqual(.right, s.answer);
    try testing.expectEqualStrings("", s.password.text());
}

test "a password as dots and as letters, with Caps Lock on, in both themes" {
    for ([_]zui.ui.Theme{ .dark, .light }, [_][]const u8{ "example-login-dark", "example-login-light" }) |theme, name| {
        for ([_]bool{ false, true }, [_][]const u8{ "-dots-2x", "-shown-2x" }) |shown, how| {
            var h: Harness = undefined;
            try h.init(testing.allocator, .{ .size = .{ 320, 220 }, .theme = theme, .motion = false, .scale = .whole(2) });
            defer h.deinit();
            var s: State = .{ .gpa = testing.allocator };
            defer s.deinit();
            _ = try h.settle(view, &s);
            h.clickNode(try h.textTarget("Name"));
            _ = h.typeText("Ada");
            h.clickNode(try h.textTarget("Password"));
            _ = h.typeText("Correct horse");
            if (shown) h.clickNode(try h.toggle("Show password"));
            h.hold(.{ .caps = true });
            _ = try h.settle(view, &s);
            var buf: [64]u8 = undefined;
            try h.expectGolden(try std.mem.print(&buf, "{s}{s}", .{ name, how }));
        }
    }
}
