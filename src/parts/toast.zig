//! A toast: a short message at the bottom of the window that goes by itself, with a button to undo what was done.
//!
//! ```zig
//! // where it happens:
//! s.said.say(ui, "3 files moved to the Trash", .{ .button = "Undo" });
//! // at the end of the view, after the last `end`:
//! if (zui.parts.toast(ui, &s.said)) putBack(s);
//! ```
//!
//! **Better than a question.** Someone who is asked each time stops reading. Do it at once and let them take it back; keep
//! `dialog` for what can't be taken back.
//!
//! **How long it stays.** Four seconds, or six with a button (`Options.stay_ns`). It waits while the pointer is on it or the keyboard is on
//! its button, and two seconds more after that. A new message takes the place of the one that is there. The app sleeps
//! meanwhile: one frame is asked for, when it is time to go.
//!
//! It is no place for what has to be read: someone may look elsewhere. It covers the bottom of the window for a moment, and only
//! its own box takes presses. Tab gets to its button last.

const draw = @import("draw");
const motion = @import("motion");
const text = @import("text");
const ui_layer = @import("ui");

const Ui = ui_layer.Ui;
const ms = 1_000_000;

/// How a message is shown.
pub const Options = struct {
    /// A button behind the words, such as "Undo". Empty: none. Up to 32 bytes.
    button: []const u8 = "",
    /// How long it stays, in ns. Null: 4 seconds, 6 with a button.
    stay_ns: ?u64 = null,
};

/// The message of a window, as the app keeps it: one is enough for all it has to say. `.{}` says nothing.
pub const Toast = struct {
    words: [max_words]u8 = undefined,
    words_len: usize = 0,
    button: [max_button]u8 = undefined,
    button_len: usize = 0,
    /// What it is doing.
    now: enum { nothing, stays, goes } = .nothing,
    /// How much of it is out of the window: 1 is all of it.
    out: motion.Track = .{ .target = 1 },
    /// When its message was said, and when it goes or went.
    came: u64 = 0,
    goes_at: u64 = 0,
    /// It waits, as the pointer or the keyboard is on it.
    waits: bool = false,
    /// Where it was drawn last.
    rect: draw.Rect = .{},

    /// So many bytes of a message are kept, in whole letters.
    pub const max_words = 160;
    /// So many of a button's words.
    pub const max_button = 32;

    /// Says `words`, which are copied, in place of what was said before.
    pub fn say(t: *Toast, ui: *const Ui, words: []const u8, options: Options) void {
        const at = ui.eventTime();
        const w = text.graphemePrefix(words, max_words);
        const b = text.graphemePrefix(options.button, max_button);
        @memcpy(t.words[0..w.len], w);
        @memcpy(t.button[0..b.len], b);
        t.words_len = w.len;
        t.button_len = b.len;
        // One that is there stays where it is, and only says something else. One that is on its way out comes back from there.
        if (t.now != .stays) t.came = at;
        t.now = .stays;
        t.waits = false;
        t.goes_at = at +| (options.stay_ns orelse @as(u64, if (b.len > 0) stays_to_press_ns else stays_ns));
    }

    /// Sends it away: what it offers can't be done any longer.
    pub fn hide(t: *Toast, ui: *const Ui) void {
        if (t.now != .stays) return;
        t.now = .goes;
        t.goes_at = ui.eventTime();
    }
};

/// How a message looks. Its colours and corners are the menus' (`Theme.menu`).
pub const Look = struct {
    /// Between it and the window's edges.
    margin: f32 = 16,
    /// The widest it gets: longer words are cut.
    widest: f32 = 520,
    /// How high it is. Null: a little higher than a button.
    height: ?f32 = null,
    /// Between its edge and the words, and between the words and the button.
    pad: f32 = 16,
    /// Between its edge and the button.
    gap: f32 = 8,
    /// How far the shadow is moved down, and how soft it is.
    shadow_dy: f32 = 4,
    /// See `shadow_dy`.
    shadow_blur: f32 = 16,
    /// How long it takes to come, and to go.
    come_ns: u64 = 220 * ms,
    /// See `come_ns`.
    go_ns: u64 = 160 * ms,
};

/// How long it stays: to read it, to read it and decide, and once the pointer left it.
const stays_ns = 4000 * ms;
const stays_to_press_ns = 6000 * ms;
const stays_after_ns = 2000 * ms;
/// How much higher than the button in it a message is.
const higher = 12;

/// Shows the message of `t`, if it has one. True in the build in which its button was pressed: it goes then.
pub fn toast(ui: *Ui, t: *Toast) bool {
    return toastWith(ui, t, .{});
}

/// `toast` with another look.
pub fn toastWith(ui: *Ui, t: *Toast, look: Look) bool {
    if (t.now == .nothing) return false;
    ui.layer("toast");
    defer ui.end();
    const button = t.button[0..t.button_len];
    const now = ui.time();
    if (t.now == .stays) {
        const under = if (ui.pointer) |p| t.rect.contains(p.x, p.y) else false;
        if (under or (button.len > 0 and ui.focus == ui_layer.id.of(ui.scopeId(), button))) {
            t.waits = true;
        } else {
            if (t.waits) t.goes_at = @max(t.goes_at, now +| stays_after_ns);
            t.waits = false;
            if (now >= t.goes_at) t.now = .goes else ui.request(.{ .at = t.goes_at });
        }
    }
    const inks = ui.theme.menu.colors;
    const high = look.height orelse ui.theme.control_height + higher;
    // It comes up from behind the window's bottom edge, and goes back there.
    const turned = if (t.now == .goes) t.out.tween(1, look.go_ns, .ease_in, t.goes_at) else t.out.tween(0, look.come_ns, .ease_out, t.came);
    turned catch unreachable; // 0 and 1 are numbers
    const out = ui.follow(&t.out).value;
    if (t.now == .goes and out >= 1) {
        t.now = .nothing;
        t.rect = .{};
        return false;
    }
    _ = ui.place(0, out * (high + 2 * look.margin));

    ui.flex(.{ .w = .grow, .h = .fixed(@floatFromInt(ui.info.size[1])), .pad = look.margin, .align_x = .center, .align_y = .end });
    defer ui.end();
    ui.flex(.{
        .dir = .stack,
        .w = .{ .max = look.widest },
        .h = .fixed(high),
        .surface = .{
            .style = .{ .radius = ui.theme.menu.radius, .exponent = ui.theme.exponent, .fill = inks.fill.on(ui.theme.background.withAlpha(1)), .border = .{ .width = ui.theme.border_width, .color = inks.border } },
            .shadow = .{ .dy = look.shadow_dy, .blur = look.shadow_blur, .color = inks.shadow },
        },
    });
    defer ui.end();
    ui.custom(.{ .w = .grow, .h = .grow }, t, ground);
    ui.flex(.{ .dir = .row, .h = .grow, .pad_x = if (button.len > 0) look.gap else look.pad, .gap = look.gap, .align_y = .center });
    defer ui.end();
    if (button.len > 0) ui.flex(.{ .pad_x = @max(look.pad - look.gap, 0) });
    ui.line(ui.theme.body, ui.faces.body, inks.text, t.words[0..t.words_len]);
    if (button.len == 0) return false;
    ui.end();
    const pressed = ui.button(button, .{ .kind = .plain }) and t.now == .stays;
    if (pressed) t.hide(ui);
    return pressed;
}

/// What lies behind it isn't pressed through it.
fn ground(t: *Toast, ui: *Ui, area: ui_layer.Area) void {
    t.rect = area.rect;
    _ = ui.handle("ground", area.rect);
}
