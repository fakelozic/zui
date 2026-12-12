//! Wrong on purpose: right to look at, but it asks for every frame while nothing moves, so the app never
//! sleeps.

const zui = @import("zui");
const motion = zui.motion;
const ms = motion.ms;

pub const State = struct { saved: ?u64 = null };

const in: motion.Part = .{ .length = ms(200) };
const out: motion.Part = .{ .start = ms(2200), .length = ms(300), .curve = .ease_in };

pub fn view(ui: *zui.Ui, s: *State) void {
    ui.column(.{ .pad = 16, .gap = 8 });
    defer ui.end();
    if (ui.button("Save", .{ .kind = .primary })) s.saved = ui.eventTime();
    const saved = s.saved orelse return;
    if (ui.time() < saved + out.end()) ui.request(.frame);
    const here = shown(s, ui.time());
    const place = ui.place(200, 40);
    ui.list.element(zui.ui.id.of(ui.scopeId(), "notice")) catch |e| return ui.fail(e);
    ui.list.box(.{ .x = place.x, .y = place.y + (1 - here) * 12, .w = 200, .h = 40 }, .{ .radius = 8, .fill = ui.theme.normal.fill.fade(here) }, null) catch |e| ui.fail(e);
}

pub fn shown(s: *const State, now: u64) f32 {
    const saved = s.saved orelse return 0;
    return in.sample(saved, now).value - out.sample(saved, now).value;
}
