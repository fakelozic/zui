# Input

`zui.input` turns the compositor's seat into events an app can use: pointer frames, keys,
modifiers and focus. It reads keys by their position on the keyboard, and by the person's
layout when libxkbcommon is installed. It repeats held keys on the app's own loop and sets the
cursor's shape. The code is in `src/input/`.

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

<!-- snippet: src/input/docs_test.zig#mode -->
```zig
switch (app.seat.keyMode()) {
    .xkb => {}, // keysyms and text in the person's layout
    .positional => std.log.info("keys by position only: {s}", .{app.seat.keyboard.why()}),
}
```

A `.keymap` event tells the app each time the mode is decided again: the compositor sends a
new keymap when the person changes layout.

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
Tab, Backspace and Delete are keys, not text. Compose sequences and dead keys (é from ´ then e)
are not read yet.

The keymap arrives as a file. zui maps it read-only, checks its size against the file first (a
short file would crash the app when read), refuses keymaps larger than 4 MiB, and always closes
the file. libxkbcommon reads it with no include paths and no environment: everything it needs
is in the keymap.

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

- **Clipboard and drag and drop** (`wl_data_device`): planned.
- **Compose and dead keys**, and input methods (`text-input-v3`): phase 4 brings text fields.
  Compose will load its xkbcommon functions as a library of their own (`os.load.Library`), so
  a library without them still gives keysyms and text.
- **More than one seat.**
- **Touch** (`wl_touch`): the `.devices` event says when there is one, but its events are not
  read.
- **Tablets and pens** (`tablet-v2`), **gestures** (pinch and swipe), **relative pointer** and
  **pointer lock**.
- **Cursor images** (from an xcursor theme) for compositors without cursor shapes.
