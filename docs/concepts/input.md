# Input

For a widget-based app, [`zui.run`](ui.md#the-runner) forwards pointer and
keyboard events to your view. Enable `.text = true` for [typed text](ui.md#typing-into-a-text-target)
that follows the user's keyboard layout, including dead keys and Compose.

If you manage the Wayland connection yourself, [`zui.input`](../../src/input/root.zig)
provides seat events, key repeat, cursor shapes, the [clipboard](#the-clipboard)
and [drag and drop](#files-and-text-dragged-in).

## The seat

A seat is one person's set of input devices: a pointer, a keyboard, maybe a touch screen.
`input.Seat` binds the first `wl_seat` the compositor offers. It takes the display's connection
and the globals it found:

<!-- snippet: src/input/docs_test.zig#init -->
```zig
try app.seat.init(&display.conn, &display.globals, .{}); // binds wl_seat and cursor shapes
defer app.seat.deinit();
```

Then every Wayland message goes to `seat.handle(m)` as well as to the display and the surfaces.
It ignores messages that aren't its own and returns at most one `input.Event` per message:

| Event | When |
|---|---|
| `.devices` | a pointer or keyboard came or went (`pointer_left`, `cancelled`, `keyboard_left` say what was lost) |
| `.pointer` | one pointer frame: enter, leave, motion, buttons and scrolling together |
| `.key` | a key was pressed, released or repeated |
| `.modifiers` | the modifier masks or the layout (group) changed: Shift, Ctrl, Alt, Super, Caps Lock, Num Lock, or a switch to another layout |
| `.focus` | the keyboard entered or left a surface |
| `.keymap` | a keymap arrived; says whether keys are read by layout (`.xkb`) or by position |

The seat follows the compositor as devices come and go. When a device goes, the app hears
about it once: a drag in progress is cancelled and keyboard focus is lost. That includes a
leave or a release still waiting for its `wl_pointer.frame` when the pointer goes: that frame
never comes out, so `.devices` reports its leave (`pointer_left`) and its ended drag
(`cancelled`) instead. `Options` sets the
highest `wl_seat` version to bind (11, the newest, by default), whether to load xkb, and the
cursor shown on entry.

A device older than `wl_seat` v3 can't be released, so its object id is gone for good each
time it is unplugged. The seat still gets a new one when it comes back (the protocol says an
old one must not be relied on), until only `input.seat.reserve_ids` ids are left; then it
reports the device absent and sets `seat.out_of_ids`, so the rest of the app keeps its ids.
No compositor of today offers a seat that old.

`seat.lastSerial()` is the serial of the latest key or button press: what a clipboard
`set_selection`, a popup's grab and a window move want.

Only one seat is used. A second seat (a second person at the same computer) is ignored.

## A whole app

The app below drags a slider, scrolls it, takes typed text and quits on Ctrl+Q. Its `handle` and
`update` fit `surface.Loop.run`:

<!-- snippet: src/input/docs_test.zig#app -->
```zig
/// An app's input: a slider dragged with the mouse, a field typed into, Ctrl+Q to quit.
const App = struct {
    seat: input.Seat = undefined,
    slider_surface: u32 = 0,
    dragging: bool = false,
    value: f32 = 0,
    typed: [64]u8 = undefined,
    typed_len: usize = 0,
    quit: bool = false,

    /// Every Wayland message goes to the seat too; it ignores what isn't its own.
    pub fn handle(app: *App, m: wl.Message) !void {
        if (try app.seat.handle(m)) |event| try app.onInput(event);
    }

    fn onInput(app: *App, event: input.Event) !void {
        switch (event) {
            .pointer => |f| {
                // A drag stays with the surface it began on, even outside it.
                if (f.target() != app.slider_surface) return;
                if (f.pressed(input.pointer.button.left)) app.dragging = true;
                if (app.dragging and (f.moved or f.entered)) app.value = std.math.clamp(f.x / 200, 0, 1);
                if (f.released(input.pointer.button.left) or f.cancelled) app.dragging = false;
                // Scrolling: logical pixels, positive is down.
                app.value = std.math.clamp(app.value - f.scroll.dy / 1000, 0, 1);
                _ = try app.seat.setCursor(if (f.surface == app.slider_surface) .pointer else .default);
            },
            .key => |k| {
                if (k.is(.q, .{ .ctrl = true })) app.quit = true; // the key marked Q, on any layout
                if (k.is(.backspace, .{}) and app.typed_len > 0) app.typed_len -= 1;
                // Text needs xkb; in positional mode it is always empty.
                const text = k.text();
                if (text.len > 0 and app.typed_len + text.len <= app.typed.len) {
                    @memcpy(app.typed[app.typed_len..][0..text.len], text);
                    app.typed_len += text.len;
                }
            },
            .focus => |f| if (!f.in) {
                app.dragging = false; // held keys, repeat and modifiers are already reset
            },
            .devices => |d| if (d.pointer_left != 0 or d.cancelled) {
                app.dragging = false; // the mouse was unplugged mid-drag
            },
            .modifiers, .keymap => {},
        }
    }

    /// After every message: key repeats that are due, then when to wake for the next.
    pub fn update(app: *App, loop: anytype) !void {
        while (app.seat.repeat(os.sys.monoNs())) |event| try app.onInput(event);
        loop.wakeAt(app.seat.deadline()); // null: no key repeats, no wake-up
    }
};
```

The test that compiles this example also runs it: it drags, scrolls, types "hi", holds "x" past
its repeat delay and presses Ctrl+Q.

## Pointer frames

The compositor sends pointer input as small events: an enter, a motion, a button, a scroll on
each axis. From `wl_pointer` version 5 it ends each group with a `frame` event, and the events
before it happened together. zui collects them and hands out one `input.Frame` per group, so a
diagonal scroll arrives as one scroll and a click with a move is one event.

A frame says:

- **where**: `surface`, `x` and `y` in logical pixels of that surface (`moved` when they
  changed, `entered` on entry, `left` with the surface it left);
- **whose**: `target()`, the one surface the frame belongs to (below);
- **buttons**: `pressed(code)` and `released(code)` for this frame; `buttons()` lists them in
  order, with the serial of each and where it happened (`x`, `y`). A press followed by a move
  in one group happened before the move, so hit-test a press at its own position, not the
  frame's;
- **scrolling**: `scroll`, below;
- **a cancelled drag**: `cancelled`, when the pointer left or vanished with a button still held.

Before version 5 there is no `frame` event, and each event is its own frame.

**One owner per frame.** A compositor may put a leave and an enter in one group: a press that
opens a popup under the pointer gives "leave the window, enter the popup", and a release can
come in the same group. The protocol says clients must not rely on either grouping, so zui
splits such a group where the surface changes: a leave comes out as a frame of its own, the
enter as the next one, and anything pending before the leave (a release, a motion) comes out
first, as the left surface's. So `frame.target()` is always the one surface a frame is about:
the popup gets its own enter, and a drag's release reaches the surface that had the press.

**Drags.** While a button is held, the pointer is captured by the surface it was pressed on.
`frame.target()` is that surface until the last button is released, even after the pointer
leaves it. If the pointer leaves for good with a button held (the compositor took it away, or
the mouse was unplugged) the frame says `cancelled`. Never wait for a release that won't come.
A compositor that takes a press for a window move or resize may keep its release without a
leave; the next press of that button counts as a fresh press, and its release ends the drag.

## Scrolling

`frame.scroll` has both axes in one place: `dx` and `dy` are the distances in logical pixels
(positive is right and down), and the two-element fields (`steps120`, `stopped`, `inverted`)
have the horizontal axis at index 0 and the vertical at 1.

| Field | Meaning |
|---|---|
| `dx`, `dy` | how far to scroll, in logical pixels |
| `steps120` | wheel clicks in 120ths (one click is 120); high-resolution wheels send less |
| `source` | wheel, finger, continuous (a trackball) or wheel tilt |
| `stopped` | the fingers lifted: a kinetic scroll can start now |
| `inverted` | "natural scrolling" is on; most apps ignore it |

Before version 8 a wheel click comes as `axis_discrete` (whole clicks) together with an `axis`
value in pixels; from version 8 the compositor sends 120ths (`axis_value120`) instead, and zui
reads those. At any version, a frame with wheel steps but no `axis` value (some compositors
send that) scrolls 15 pixels a click.

With `Ui`, [scrolling](scrolling.md) does all of this.

## Keys by position, or by layout

zui reads keys in one of two **modes**:

- **Positional.** `input.Key` names each key by where it sits on a US keyboard: `.q` is the key
  right of Tab on every layout, even where it prints "a" (French) or "'" (Dvorak). Shift, Ctrl,
  Alt, Super, Caps Lock and Num Lock come from the compositor's modifier masks. There is no text,
  and shortcuts go by position.
- **xkb.** zui loads libxkbcommon at run time (`dlopen`, never linked), reads the compositor's
  keymap and adds to each key event its keysym (`k.sym`), the text it types (`k.text()`) in
  the person's layout, and the Latin letter it is labelled with (`k.label`). The positional key
  is still there (`k.key`), for games and players.

xkb is used when the library loads and the keymap reads. Otherwise keys fall back to positions,
and `seat.keyboard.why()` says why in a few words: the library is missing, the keymap is broken,
or `Options.xkb` is off.

Reading the keymap takes about 0.6 ms. With `Options.keymap = .on_focus` it waits until a window of
ours gets the keyboard, so the first picture comes sooner; `zui.run` does that. The first key press
is still read right. Until then `keyMode()` says `.positional`.

<!-- snippet: src/input/docs_test.zig#mode -->
```zig
switch (app.seat.keyMode()) {
    .xkb => {}, // keysyms and text in the person's layout
    .positional => std.log.info("keys by position only: {s}", .{app.seat.keyboard.why()}),
}
```

A `.keymap` event tells the app each time the mode is decided again: the compositor sends a
new keymap when the person changes layout. It doesn't come each time the window gets the focus.

`KeyEvent.is(key, mods)` matches a shortcut: a key and exactly those of Shift, Ctrl, Alt and
Super, so Ctrl+Shift+Q doesn't count as Ctrl+Q. A modifier counts when it is held, latched or
locked (a Shift Lock, a StickyKeys Ctrl), the same in both modes. Caps Lock and Num Lock are
reported (`mods.caps_lock`, `mods.num_lock`) but shortcuts ignore them, as GTK does. While the
Caps Lock key is being pressed to turn it off, `caps_lock` still reads true.

Which key is `.z`? In xkb mode a letter is the key labelled with it, as in GTK, Qt and
Chromium: on a German keyboard Ctrl+Z is the key marked Z (where a US keyboard has Y). With a
non-Latin layout such as Russian next to a Latin one, the letter comes from the Latin layout on
the same key, the way Qt finds it; with a Russian layout alone there is no Latin label, and the
letter goes by position. That holds for the keys where Greek and Hebrew have punctuation too:
Greek's ";" is on the Q key, so Ctrl with it is Ctrl+Q. A key that types something else in a Latin
layout is no letter: not AltGr+L typing "ł", not the arrows Neo has on letter keys, and not
Turkish "ı", which sits where US has I while "i" has its own key. Other keys (digits, punctuation, F-keys, arrows) go by position, except
that a key labelled with a letter belongs to that letter: on French AZERTY the key where US has
";" is `.m`. In positional mode everything goes by position.

Text never holds control characters: Ctrl+A types nothing. Ctrl with a letter outside ASCII still
gives that letter (Ctrl and the Russian "а"), so a text field checks `mods.ctrl` first. Enter,
Tab, Backspace and Delete are keys, not text. Dead keys and Compose sequences (é from ´ then e)
are opt-in: see the next section.

The keymap arrives as a file. zui maps it read-only, checks its size against the file first (a
short file would crash the app when read), refuses keymaps larger than 4 MiB, and always closes
the file. libxkbcommon reads it with no include paths and no environment: everything it needs
is in the keymap.

## Typed text: dead keys and Compose

A key event's text is one key's text, at most 16 bytes, and it can't say "´ then e is é". An app
with text fields turns on `Options.compose`. Then typed text comes on its own, as an
`input.Commit`, and key events carry no text at all (`k.text()` is empty), so nothing is typed
twice:

<!-- snippet: src/input/docs_test.zig#compose -->
```zig
try field.seat.init(&display.conn, &display.globals, .{ .compose = .of(env) });
defer field.seat.deinit();
```

`.of(env)` picks the sequences the person's locale has (`LC_ALL`, `LC_CTYPE`, `LANG`, as
`setlocale` does), with their own `~/.XCompose` on top, the way GTK and Qt read them. A locale
the system has no file for gets "C"'s, which has the same dead keys. `.text(...)` gives the
sequences themselves, for tests.

`seat.takeCommit()` hands out what was typed. It is a pull, not a new `input.Event`, so apps that
switch over every event don't change. Take it after every `handle` and after the repeats in
`update`:

<!-- snippet: src/input/docs_test.zig#commit -->
```zig
/// A text field that takes dead keys and Compose: text comes as commits, keys as events.
const Field = struct {
    seat: input.Seat = undefined,
    surface: u32 = 0,
    text: [256]u8 = undefined,
    len: usize = 0,

    pub fn handle(f: *Field, m: wl.Message) !void {
        if (try f.seat.handle(m)) |event| f.onInput(event);
        f.takeText();
    }

    pub fn update(f: *Field, loop: anytype) void {
        while (f.seat.repeat(os.sys.monoNs())) |event| f.onInput(event);
        f.takeText(); // the key that ended a sequence repeats as text alone
        loop.wakeAt(f.seat.deadline());
    }

    fn onInput(f: *Field, event: input.Event) void {
        switch (event) {
            // Keys are for editing and shortcuts; `k.text()` is empty with compose on.
            .key => |k| if (k.state != .released and k.is(.backspace, .{})) f.eraseOne(),
            else => {},
        }
    }

    /// After every message: what was typed. Take it even when nothing wants it, or the next
    /// commit for another surface replaces it.
    fn takeText(f: *Field) void {
        const c = f.seat.takeCommit() orelse return;
        if (c.surface != f.surface) return;
        const t = c.text(); // owned by `c`: up to `input.Commit.max` bytes, never a control
        if (f.len + t.len > f.text.len) return;
        @memcpy(f.text[f.len..][0..t.len], t);
        f.len += t.len;
    }

    fn eraseOne(f: *Field) void {
        // One code point; a real field erases a grapheme (`text.unicode`).
        while (f.len > 0) {
            f.len -= 1;
            if (f.text[f.len] & 0xc0 != 0x80) break;
        }
    }
};
```

What the seat does with each key:

- **A plain key** gives its key event, as ever, and commits its text. A held key's repeats do
  the same.
- **A dead key, or a key in the middle of a sequence**, gives no key event at all: not its
  press, its repeats or its release. It types nothing, and since nothing repeats, the app has no
  wake-up to wait for.
- **The key that ends a sequence** commits the sequence's text (é) and gives no key event, so
  "´ Space" typing "'" can't press a focused button too. Held down, it repeats as itself (e), as
  text alone. A one-key sequence (`<KP_Separator> : "."`) repeats its own text.
- **A key that breaks a sequence off** (´ then f, which has no sequence) is swallowed with the
  accent, as GTK and Ghostty do. Backspace in a sequence takes back only the accent.
- **Ctrl, Alt or Super held** ends any sequence and commits nothing: the key event is a shortcut.
  AltGr is none of them, so AltGr+E types € on a German keyboard. The key event of a shortcut
  goes by the key, never by the text: Ctrl+Shift+Z stays Ctrl+Shift+Z.
- **Focus leaving or coming, a new keymap or a switch of layout** forgets a sequence begun, so the
  next letter types itself. Keys that a sequence swallowed still come up unseen.

A commit owns its text (up to `input.Commit.max`, 255 bytes, the most a Compose result can be)
and says which surface had focus, with the serial and time of its key. It is never empty and
never holds a control character: a sequence that gives one (`<Multi_key> <b> : BackSpace`) types
nothing. Text typed while no surface has focus is dropped. Text not taken yet is joined with the
next for the same surface, up to 255 bytes; past that, or for another surface, the new commit
replaces it, so an app that takes after every message loses nothing.

Compose needs xkb mode and the library's compose functions (`os.load.Library`, apart from the
keymap's). Without the compose functions (or the locale's file), keys type as without
`Options.compose`, still as commits; in positional mode nothing is typed at all. Either way
`seat.keyboard.composeWhy()` says why in a few words.

## Key repeat

A held key repeats on the app's own loop, not on a timer thread. The compositor says how fast
(`repeat_info`: a delay, then a rate per second); a rate of 0 turns repeat off. Only keys that
repeat do: letters, digits, arrows, Backspace, not Shift or Caps Lock. With xkb, the keymap says
which keys repeat.

`seat.deadline()` is when the next repeat is due, or null. `seat.repeat(now)` returns each one
that is due. The app's `update` collects them, then tells the loop when to wake (see
`update` in the example above). A late wake-up gives one repeat, not a burst to catch up.

A repeat stops when the key is released, another key that repeats is pressed (Shift doesn't
stop it), the surface loses focus, or a new keymap arrives. With xkb each repeat is read again,
so holding "a" and pressing Shift turns the repeats into "A". zui takes rates up to 200 a
second and delays up to 5 seconds, the range of KDE's keyboard settings.

From `wl_keyboard` version 10 the compositor may repeat keys itself and send them as
`repeated`. zui then passes them on as they come and never repeats them a second time.

## Cursor shapes

With `wp_cursor_shape_manager_v1` the compositor draws the cursor itself, from a name: the
pointer hand, the text I-beam, a resize arrow. zui needs no cursor theme and no images.

- On every enter, the seat sets the shape the app last asked for with `setCursor`
  (`Options.cursor`, the arrow by default, until it has asked). The compositor needs the
  enter's serial, and a cursor set before it is forgotten.
- `seat.setCursor(shape)` changes it while the pointer is on the app's surfaces. Setting the
  same shape twice sends nothing. It returns `seat.canShapeCursor()`.
- `.hidden` hides the cursor (`wl_pointer.set_cursor` with no surface); the next shape shows it
  again.
- Shapes added in version 2 of the protocol (`dnd_ask`, `all_resize`) fall back to the arrow on
  a version 1 compositor.

Without the protocol (`seat.canShapeCursor()` is false, `setCursor` returns false), zui leaves
the cursor alone and sends nothing, `.hidden` included: a cursor hidden that way could only be
shown again by drawing a cursor image, so it would stay hidden. The compositor then shows
whatever it showed last, often the arrow, sometimes the resize arrow of the window border just
crossed. Cursor images from an xcursor theme for such compositors are not drawn yet (below).

`input.Shape.forEdge(edge)` is the arrow for a window edge that resizes, from
[`surface.Chrome.edgeAt`](surfaces.md#a-window-without-a-title-bar).

## The clipboard

`input.Clipboard` copies and pastes text, files and pictures (as PNG or JPEG files). On Wayland the bytes go straight from one
app to the other through a pipe, when they are pasted, so each app can keep the other waiting:
one that hangs would freeze yours. zui never waits, in either direction.

<!-- snippet: src/input/docs_test.zig#clipboard-start -->
```zig
app.clipboard = try .init(gpa, &display.conn, &display.globals, seat.id);
defer app.clipboard.deinit();
```

Pass every Wayland message to `clipboard.handle(m)`, and put its `fd` in the loop once: it wakes
the loop when an app that is reading what you copied can take more.

<!-- snippet: src/input/docs_test.zig#clipboard-loop -->
```zig
_ = try loop.add(app.clipboard.fd, std.os.linux.POLL.IN); // once
```

<!-- snippet: src/input/docs_test.zig#clipboard -->
```zig
/// Copy and paste. Nothing here waits for the other app.
const Clip = struct {
    gpa: std.mem.Allocator,
    clipboard: input.Clipboard,
    /// A paste on its way from another app, and its place in the loop.
    pasting: ?input.clipboard.Reading = null,
    slot: ?usize = null,
    text: std.ArrayList(u8) = .empty,

    fn copy(app: *Clip, text: []const u8, seat: *const input.Seat) !void {
        try app.clipboard.copy(.{ .text = text }, seat.lastSerial());
    }

    fn paste(app: *Clip) !void {
        app.drop(); // a new paste replaces one still on its way
        switch (try app.clipboard.paste(.text, 1 << 20)) { // 1 MB at most
            .none => {},
            .now => |s| { // what this app copied itself
                defer app.gpa.free(s);
                try app.text.appendSlice(app.gpa, s);
            },
            .reading => |r| app.pasting = r,
        }
    }

    fn drop(app: *Clip) void {
        if (app.pasting) |*r| r.deinit();
        app.pasting = null;
    }

    /// On every update.
    fn step(app: *Clip, loop: anytype, now: u64) !void {
        app.clipboard.step(now); // carries on with what other apps are reading
        if (app.slot) |i| loop.remove(i);
        app.slot = null;
        const r = if (app.pasting) |*r| r else return;
        const whole = r.step(now) catch return app.drop(); // too long, or the other app hangs
        if (whole) {
            try app.text.appendSlice(app.gpa, r.got.items);
            return app.drop();
        }
        app.slot = try loop.add(r.fd, std.os.linux.POLL.IN);
        loop.wakeAt(r.until);
    }
};
```

- **A paste gives up after 2 s of silence** (`patience_ns`). A slow app that keeps sending is not
  given up on. An app that reads what *you* copied may pause as long as it likes: cut off, it would take
  the part it has for the whole. Only when 16 read at once does the one idle longest lose its place. A paste past the most bytes you allow fails: it is whole or nothing.
- **A copy needs a serial**: `seat.lastSerial()`, from the key or click that asked for it. A
  compositor may ignore a copy without one.
- **Files.** `Content` takes the same files in each form: `files` (GNOME's
  `x-special/gnome-copied-files`: "copy" or "cut", then an address on each line), `uris`
  (`text/uri-list`) and `text`. `cut` marks them for KDE too.
- **Read a cut from both.** Dolphin offers `text/uri-list` and `application/x-kde-cutselection`
  only, so a file manager that looks for GNOME's mark alone pastes Dolphin's cut as a copy. Ask
  for `.uris`, then `.kde_cut` ("1" is a cut); copy when the mark can't be read.
- **`has(kind)`** says what is there without reading it. A window sees another app's clipboard
  only while it has the keyboard.
- **SIGPIPE.** An app that stops reading closes the pipe, and writing to it would end your
  program: Zig's start-up doesn't turn that signal off when `main` takes `std.process.Init.Minimal`.
  `Clipboard.init` does.
- What the app copied goes when it exits, unless a clipboard manager kept it (Plasma's does).

### What the middle button pastes

Linux has a second, smaller clipboard: the words picked last, in any app, which the middle button pastes. Nobody copies them, and
the clipboard stays as it is. [Text fields](text-field.md) do it by themselves. An app that draws its own text, such as a terminal:

- calls `clipboard.pick(words, seat.lastSerial())` once, when the selecting drag is over, and never with a password;
- calls `clipboard.pastePicked(most)` when the middle button goes down. It gives a `Reading` like any other paste, also for the app's
  own words, or null when nothing is picked.

A person can switch this off. KDE then doesn't offer it, and both calls do nothing. GNOME only says so in its settings:
`dbus.look.Look.middle_paste` has it, and the app does neither when it is false.

## Dragging files and text into other apps

`Clipboard.drag` hands what the pointer holds to the compositor, which carries it over every
window. Only the compositor knows which window is under the pointer: with another app's window on
top of yours, your own pointer events look as if it were over yours. So start it as soon as the
person drags, also for drags that may end in your own window.

<!-- snippet: src/input/docs_test.zig#drag -->
```zig
/// Drags `uris` out of `window`, held by the button press `serial` (`Button.serial`).
fn dragOut(clipboard: *input.Clipboard, window: u32, serial: u32, uris: []const u8) !void {
    try clipboard.drag(.{ .uris = uris }, .{ .origin = window, .serial = serial, .move = true });
}

/// After every `clipboard.handle(m)`. Returns where it was dropped in this app's own window.
fn dragSays(clipboard: *input.Clipboard, last: *[2]f64) !?[2]f64 {
    switch (clipboard.takeDrag() orelse return null) {
        .over => |o| { // over one of our own surfaces
            last.* = .{ o.x, o.y };
            try clipboard.acceptDrag(o.x < 100); // only the left side takes it here
        },
        .dropped => return last.*,
        .out, .action, .ended => {},
    }
    return null;
}
```

- **The serial is the button press's** (`Button.serial`), not `seat.lastSerial()`: Ctrl pressed
  meanwhile would be the last one, and the compositor ignores a drag that no held button began.
- **The pointer leaves your window** while the drag goes on, with its button still down
  (`Frame.cancelled`), and the keyboard may too. That is not the end of the drag.
- **`action`** says whether dropping would copy or move, from the keys the person holds. Your own
  `Mods` may be old by then.
- **Nothing moves by itself.** With `.move = true` another app may move the files; it does that
  itself, and you never delete them.
- **A picture beside the pointer:** a `surface.Surface` with no role, given as `icon`. After `drag`,
  give it a size with `configure` and draw it once (`frame_callbacks = false`).
- **Apps in a sandbox** (Flatpak) can't open the paths in `uris`. `dbus.files.Share` asks the desktop
  for a key for them; give that as `transfer`.
- It needs `wl_data_device_manager` 3 (every current desktop); `drag` fails with `Unsupported`
  below that.

## Files and text dragged in

What another app drags over your window comes through `Clipboard.takeIncoming`. Another window of
your own app is another app too when it is a process of its own. It is turned down until you say
otherwise: an app that never asks needs no code for it.

<!-- snippet: src/input/docs_test.zig#drag-in -->
```zig
/// What is dragged over the window, from the first `over` until it leaves or is dropped.
const Guest = struct {
    /// The files' addresses, on their way or all there. Its `fd` goes into the loop.
    files: ?input.clipboard.Reading = null,
    whole: bool = false,
    /// Whether letting go would copy or move.
    does: input.clipboard.DragAction = .none,

    /// After every `clipboard.handle(m)`. True: they were dropped here, for `does` to be done.
    fn hear(g: *Guest, clipboard: *input.Clipboard) !bool {
        switch (clipboard.takeIncoming() orelse return false) {
            .over => |o| {
                if (g.files == null) g.files = try clipboard.readIncoming(.uris, 1 << 20);
                // Only the left side takes them, once it is known what they are.
                const ok = g.whole and o.x < 100;
                try clipboard.acceptIncoming(if (ok) .{ .kind = .uris, .move = true } else null);
            },
            .action => |a| g.does = a,
            .out => g.end(),
            .dropped => return true,
        }
        return false;
    }

    fn end(g: *Guest) void {
        if (g.files) |*f| f.deinit();
        g.* = .{};
    }
};
```

- **Read it while it is over the window**, to see whether you can take it. `readIncoming` gives a
  `Reading`, as a paste does, so a slow app holds up nothing. Take nothing before it is `whole`.
- **Answer every `over`** with `acceptIncoming`: how it is taken there, or null. The pointer shows
  it, and letting go where it isn't taken comes as `out`.
- **`action` is what to do** when it is dropped: the keys held and what the other app allows have
  been counted in. The other app may allow only a copy.
- **With files, you do the moving.** The app they come from only lets go of them.
- **After `dropped`, always `finishIncoming`**: true when you took it, false when nothing came of
  it. The other app waits for one or the other. If your `Reading` isn't through, finish after it.
- **Your own drags never come this way**: they are `takeDrag`'s, over your own windows too.
- It needs `wl_data_device_manager` 3, as `drag` does; below that everything is turned down.

## Testing

`input.testing.Compositor` is a scripted compositor that offers a seat with a pointer and a
keyboard, sends keymaps (good or broken ones) and records what the app asked for: devices,
releases, cursor shapes. Like a real compositor it sends the modifiers after every keyboard
enter and can put a release, a leave and an enter in one frame (`movePointer`); a cursor request
whose serial no enter had is recorded in `problems`, and the harness's `pump` fails on it. `input.testing.Harness` wires a seat to it and pumps messages with an
explicit time, so repeat tests are exact. The fuzz test sends random devices, events, keymaps
and malformed messages, and checks that no file descriptor leaks, that repeats never burst and
that every pointer frame has one owner.

## What isn't there yet

- **Input methods** (`text-input-v3`, and preedit: the accent shown while a sequence goes on).
  Commits are the place their text will come from.
- **More than one seat.**
- **Touch** (`wl_touch`): the `.devices` event says when there is one, but its events are not
  read.
- **Tablets and pens** (`tablet-v2`), **gestures** (pinch and swipe), **relative pointer** and
  **pointer lock**.
- **Cursor images** (from an xcursor theme) for compositors without cursor shapes.
