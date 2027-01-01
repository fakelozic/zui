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
    /// When it came, and when it goes or went.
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
        // One that is there stays where it is, and only says something else.
        if (t.now != .stays) t.came = at;
        t.now = .stays;
        t.waits = false;
        t.goes_at = at +| (options.stay_ns orelse @as(u64, if (b.len > 0) 6000 * ms else 4000 * ms));
    }

    /// Sends it away: what it offers can't be done any longer.
    pub fn hide(t: *Toast, ui: *const Ui) void {
        if (t.now != .stays) return;
        t.now = .goes;
        t.goes_at = ui.eventTime();
    }
};

const margin: f32 = 16;
const widest: f32 = 520;

/// Shows the message of `t`, if it has one. True in the build in which its button was pressed: it goes then.
pub fn toast(ui: *Ui, t: *Toast) bool {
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
            if (t.waits) t.goes_at = @max(t.goes_at, now +| 2000 * ms);
            t.waits = false;
            if (now >= t.goes_at) t.now = .goes else ui.request(.{ .at = t.goes_at });
        }
    }
    const look = ui.theme.menu.colors;
    const high = ui.theme.control_height + 12;
    // It comes up from behind the window's bottom edge, and goes back there.
    var out = 1 - ui.progress(.{ .length = 220 * ms }, t.came);
    if (t.now == .goes) {
        const gone = ui.progress(.{ .length = 160 * ms, .curve = .ease_in }, t.goes_at);
        if (gone >= 1) {
            t.now = .nothing;
            t.rect = .{};
            return false;
        }
        out = @max(out, gone);
    }
    _ = ui.place(0, out * (high + 2 * margin));

    ui.flex(.{ .w = .grow, .h = .fixed(@floatFromInt(ui.info.size[1])), .pad = margin, .align_x = .center, .align_y = .end });
    defer ui.end();
    ui.flex(.{
        .dir = .stack,
        .w = .{ .max = widest },
        .h = .fixed(high),
        .surface = .{
            .style = .{ .radius = ui.theme.menu.radius, .exponent = ui.theme.exponent, .fill = look.fill.on(ui.theme.background.withAlpha(1)), .border = .{ .width = 1, .color = look.border } },
            .shadow = .{ .dy = 4, .blur = 16, .color = look.shadow },
        },
    });
    defer ui.end();
    ui.custom(.{ .w = .grow, .h = .grow }, t, ground);
    ui.flex(.{ .dir = .row, .h = .grow, .pad_x = if (button.len > 0) 8 else 16, .gap = 8, .align_y = .center });
    defer ui.end();
    if (button.len > 0) ui.flex(.{ .pad_x = 8 });
    ui.line(ui.theme.body, ui.faces.body, look.text, t.words[0..t.words_len]);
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
