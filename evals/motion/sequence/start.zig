//! Builds, and fails the check: there is no notice yet.

const zui = @import("zui");

pub const State = struct { saved: ?u64 = null };

pub fn view(ui: *zui.Ui, s: *State) void {
    ui.column(.{ .pad = 16, .gap = 8 });
    defer ui.end();
    if (ui.button("Save", .{ .kind = .primary })) s.saved = ui.eventTime();
}

pub fn shown(s: *const State, now: u64) f32 {
    _ = s;
    _ = now;
    return 0;
}
