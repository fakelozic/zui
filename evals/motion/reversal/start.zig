//! Builds, and fails the check: the marker jumps. Make it move.

const zui = @import("zui");

pub const State = struct { chosen: usize = 0 };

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
    ui.list.element(zui.ui.id.of(ui.scopeId(), "marker")) catch |e| return ui.fail(e);
    ui.list.box(.{ .x = place.x + marker(s, ui.time()), .y = place.y, .w = 80, .h = 8 }, .{ .fill = ui.theme.focus }, null) catch |e| ui.fail(e);
}

pub fn marker(s: *const State, now: u64) f32 {
    _ = now;
    return @floatFromInt(s.chosen * 100);
}
