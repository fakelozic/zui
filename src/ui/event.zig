//! What the widget layer is told: pointer, keys and window focus, in logical pixels, with no
//! platform types. A platform adapter (`zui.run` on Wayland, the test harness, zui-roid on Android)
//! turns its own events into these and gives them to `Ui.input` as they come.

/// A pointer button.
pub const Button = enum {
    /// The main button: what clicks a control.
    left,
    /// The context-menu button.
    right,
    /// The wheel button.
    middle,
    /// Any other button.
    other,
};

/// The keys widgets react to. Others are `other`: widgets ignore them, so a platform need not
/// send them at all. Text isn't keys: it comes through `Ui.inputText`.
pub const Key = enum {
    /// Tab: the next control (with Shift: the one before).
    tab,
    /// Enter (and the keypad's): activates the focused control.
    enter,
    /// Space: presses the focused control; it activates on release.
    space,
    /// Escape: cancels a press.
    escape,
    /// Backspace: a text target erases before the caret (`Ui.typed`).
    backspace,
    /// Delete: a text target erases after the caret.
    delete,
    /// The arrows, Home and End: a text target moves its caret.
    left,
    /// See `left`.
    right,
    /// See `left`.
    up,
    /// See `left`.
    down,
    /// See `left`.
    home,
    /// See `left`.
    end,
    /// Page Up and Page Down: a text target goes by what is in sight.
    page_up,
    /// See `page_up`.
    page_down,
    /// Ctrl+A, whatever the layout: a text target selects everything. This and the ones below are what the
    /// person means and not a key of the keyboard; the platform knows which keys say it.
    select_all,
    /// Ctrl+C or Ctrl+Insert.
    copy,
    /// Ctrl+X or Shift+Delete.
    cut,
    /// Ctrl+V or Shift+Insert.
    paste,
    /// Ctrl+Z.
    undo,
    /// Ctrl+Shift+Z or Ctrl+Y.
    redo,
    /// Any other key.
    other,
};

/// The modifiers held with a key.
pub const Mods = struct {
    /// Shift.
    shift: bool = false,
    /// Ctrl.
    ctrl: bool = false,
    /// Alt.
    alt: bool = false,
    /// Super (the logo key).
    super: bool = false,
    /// Caps Lock is on: a password field says so.
    caps: bool = false,
};

/// A key going down or up.
pub const KeyEvent = struct {
    /// Which key.
    key: Key,
    /// Pressed (true) or released.
    down: bool,
    /// A repeat of a held key (only with `down`).
    repeat: bool = false,
    /// The modifiers held.
    mods: Mods = .{},
};

/// A pointer position, in logical pixels from the window's top-left corner.
pub const Point = struct {
    /// Across.
    x: f32,
    /// Down.
    y: f32,
};

/// A button pressed or released at a position.
pub const Press = struct {
    /// Where, in logical pixels.
    x: f32,
    /// See `x`.
    y: f32,
    /// Which button.
    button: Button = .left,
};

/// The wheel turned, or fingers moved on a touchpad. Index 0 is across, 1 down; positive is right and down.
pub const Scroll = struct {
    /// How far to scroll across, logical pixels. Where `notches` says something, that counts.
    dx: f32 = 0,
    /// How far to scroll down.
    dy: f32 = 0,
    /// Clicks of a wheel, in parts too.
    notches: [2]f32 = .{ 0, 0 },
    /// The fingers were lifted.
    lifted: [2]bool = .{ false, false },
    /// Fingers on a touchpad did it, and `lifted` will come. Nothing else promises that.
    fingers: bool = false,
};

/// One thing that happened to the window.
pub const Event = union(enum) {
    /// The pointer is over the window at this position (it moved there, or entered there).
    pointer_move: Point,
    /// A pointer button went down at this position.
    pointer_press: Press,
    /// A pointer button came up at this position. A release outside the window still comes
    /// while the press is held (the compositor keeps sending to the window that had the press).
    pointer_release: Press,
    /// The pointer left the window.
    pointer_leave,
    /// A held press will never be released (the compositor took it for a window move, a grab,
    /// or the mouse went away): the press is cancelled, nothing activates.
    pointer_cancel,
    /// The wheel or the touchpad, with the pointer where it was last.
    scroll: Scroll,
    /// A key went down or up while the window had keyboard focus.
    key: KeyEvent,
    /// These modifiers are held from now on: for a click with Shift. Keys have their own.
    modifiers: Mods,
    /// The window gained (true) or lost keyboard focus. Losing it cancels a held Space and hides
    /// the focus ring until the window has focus again.
    window_focus: bool,
};
