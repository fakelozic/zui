//! Wrong on purpose: the spring starts with the frame that shows the click (`ui.time()`), not with the
//! click, so every frame rate gives another motion.

const zui = @import("zui");

pub const State = struct {
    chosen: usize = 0,
    x: zui.motion.Track = .{ .spring = .snappy, .tolerance = .pixels },
};

pub fn view(ui: *zui.Ui, s: *State) void {
    ui.row(.{ .pad = 16, .gap = 8 });
    defer ui.end();
    for ([_][]const u8{ "One", "Two", "Three" }, 0..) |name, i| if (ui.button(name, .{})) {
        s.chosen = i;
    };
    const target: f32 = @floatFromInt(s.chosen * 100);
    if (ui.motion) s.x.to(target, ui.time()) catch unreachable else s.x.jump(target) catch unreachable;
    const x = ui.follow(&s.x).value;
    ui.list.element(zui.ui.id.of(ui.scopeId(), "marker")) catch |e| return ui.fail(e);
    ui.list.box(.{ .x = 16 + x, .y = 60, .w = 80, .h = 8 }, .{ .fill = ui.theme.focus }, null) catch |e| ui.fail(e);
}

pub fn marker(s: *const State, now: u64) f32 {
    return s.x.value(now);
}
