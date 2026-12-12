//! A working answer.

const zui = @import("zui");

pub const State = struct {
    chosen: usize = 0,
    x: zui.motion.Track = .{ .spring = .snappy, .tolerance = .pixels },
};

pub fn view(ui: *zui.Ui, s: *State) void {
    ui.column(.{ .pad = 16, .gap = 8 });
    defer ui.end();
    {
        ui.row(.{ .gap = 8 });
        defer ui.end();
        for ([_][]const u8{ "One", "Two", "Three" }, 0..) |name, i| if (ui.button(name, .{})) {
            s.chosen = i;
        };
    }
    const place = ui.place(300, 8);
    const x = ui.animate(&s.x, @floatFromInt(s.chosen * 100));
    ui.list.element(zui.ui.id.of(ui.scopeId(), "marker")) catch |e| return ui.fail(e);
    ui.list.box(.{ .x = place.x + x, .y = place.y, .w = 80, .h = 8 }, .{ .fill = ui.theme.focus }, null) catch |e| ui.fail(e);
}

pub fn marker(s: *const State, now: u64) f32 {
    return s.x.value(now);
}
