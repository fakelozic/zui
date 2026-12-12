//! A working answer.

const zui = @import("zui");
const motion = zui.motion;
const ms = motion.ms;

pub const State = struct { saved: ?u64 = null };

const notice: motion.Keyframes = .{ .keys = &.{
    .{ .at = 0, .value = 0 },
    .{ .at = ms(200), .value = 1, .curve = .ease_out },
    .{ .at = ms(2200), .value = 1 },
    .{ .at = ms(2500), .value = 0, .curve = .ease_in },
} };

pub fn view(ui: *zui.Ui, s: *State) void {
    ui.column(.{ .pad = 16, .gap = 8 });
    defer ui.end();
    if (ui.button("Save", .{ .kind = .primary })) s.saved = ui.eventTime();
    const saved = s.saved orelse return;
    const in = ui.show(notice.sample(saved, ui.time()));
    if (in == 0) return;
    const place = ui.place(200, 40);
    ui.list.element(zui.ui.id.of(ui.scopeId(), "notice")) catch |e| return ui.fail(e);
    ui.list.box(.{ .x = place.x, .y = place.y + (1 - in) * 12, .w = 200, .h = 40 }, .{ .radius = 8, .fill = ui.theme.normal.fill.fade(in) }, null) catch |e| ui.fail(e);
}

pub fn shown(s: *const State, now: u64) f32 {
    return if (s.saved) |saved| notice.sample(saved, now).value else 0;
}
