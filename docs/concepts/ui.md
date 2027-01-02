# Widgets: `Ui` and `zui.run`

zui's widget layer is immediate mode ([decision 0001](../decisions/0001-immediate-mode.md)): the
app describes its screen from its own state every frame, and a widget call that was activated
returns `true`. This page covers the `Ui` core, the button, the window runner
and the headless test harness. See [Controls](controls.md) for toggles, segmented choices and sliders.
The code is in `src/ui/` (portable: it imports only `draw`,
`text` and `motion`) and `src/run/` (the Wayland side).

## The first app

The [complete counter](../../examples/counter/main.zig) imports `std` and `zui` and
includes a headless test. Here are its state, entry point and view. The
[build instructions](../getting-started.md#adding-zui-to-an-app) say how to make an app of it.

<!-- snippet: examples/counter/main.zig#counter -->
```zig
/// The counter's only application state.
pub const State = struct { count: u32 = 0 };

/// Opens the counter's window; returns when it is closed.
pub fn main(init: std.process.Init) !void {
    var state: State = .{};
    try zui.run(init, State, &state, .{
        .app_id = "io.github.fakelozic.counter",
        .title = "Counter",
        .size = .{ 320, 220 },
        .min_size = .{ 160, 130 },
        .view = view,
    });
}

/// Draws the current count and handles the button.
pub fn view(ui: *zui.Ui, s: *State) void {
    ui.column(.{ .pad = 16, .gap = 10 });
    defer ui.end();

    ui.heading("Counter");
    ui.label("Count: {d}", .{s.count});
    if (ui.button("Add one", .{ .kind = .primary })) s.count += 1;
}
```

`zig build examples` builds it into `zig-out/bin/counter`; run it inside a Wayland session.
`ZUI_THEME=light zig-out/bin/counter` picks the light theme.

`zui.run` opens the window, runs the loop, and calls `view` whenever a frame is due. It returns
when the window is closed. The app owns its state; `Ui` keeps only what widgets need between
frames.

## A frame

`Ui.beginFrame`, then the view, then `Ui.endFrame`. `endFrame` gives a `draw.List` (the frame's
drawing commands) and the device rectangles that changed since the last frame. `Ui` never touches
pixels or a window. The runner (or the test harness) replays the list into the changed rectangles
only.

A widget call can't fail. The first error of a frame (out of memory, a container
left open) is kept and returned by `endFrame`. The frame after an error is drawn whole.

**Frames only when needed.** `Ui.input` takes each event as it comes and says whether a frame is
needed. A pointer moving over nothing needs none. A hover fade, a release fade or [something that
moves](motion.md) asks for frames until it ends, then stops. A view can also ask for one frame at a later
time (`Ui.request`): the window sleeps until then (`Ui.deadline`). A window with nothing changing sleeps in `poll` with no timeout: no
CPU and no wake-ups (measured on Mutter, below).

**Events have their time.** `Ui.inputAt(event, at)` takes an event with the moment it happened, and what
it starts (a fade, a track, a timeline) starts then and not with the next frame. `zui.run` and the
harness always use it. With `Ui.input` the next frame's time stands in.

**A click shows at once.** A click is counted in the next frame that builds its button, and that
frame asks for one more, so anything the click changed above the button (the count here) is
drawn in the same presented frame. The runner handles queued clicks in order before presenting.
If you run your own loop, read `Ui.buildLimit()` once before the first build. Repeat while
`ui.needs` is true, up to that limit, accumulating damage from every build.

## Ids and state

A widget's id is a 64-bit hash of its label in its parent's scope
([decision 0005](../decisions/0005-widget-ids.md)). Hover, press, focus and fades are kept per id
and dropped a few frames after the widget stops being built.

**A label that changes needs a `.key`**, or its id changes with it and the button loses focus:

<!-- snippet: src/ui/docs_test.zig#key -->
```zig
fn playerView(ui: *Ui, s: *Player) void {
    ui.column(.{ .pad = 16 });
    defer ui.end();
    // One button, two labels: the key keeps its id (and its focus) when the label changes.
    const words = if (s.playing) "Pause" else "Play";
    if (ui.button(words, .{ .key = "play" })) s.playing = !s.playing;
}
```

**Rows that share a label need a scope.** `scope` takes a string or a plain value; use the item's own id, not its
index, so state follows the item when the list changes:

<!-- snippet: src/ui/docs_test.zig#scope -->
```zig
fn inboxView(ui: *Ui, s: *Inbox) void {
    ui.column(.{ .pad = 8, .gap = 4 });
    defer ui.end();
    for (s.ids) |message| {
        // Every row says "Remove": a scope per row, keyed by the message's own id, tells them apart.
        ui.scope(message);
        defer ui.end();
        ui.label("Message {d}", .{message});
        if (ui.button("Remove", .{ .kind = .plain })) s.removed = message;
    }
}
```

**Without one, two widgets have one id, and zui can't know which of them a click was for.** The list may change between the
press and the next picture, and then the click would delete the wrong file. What happens depends on who runs it:

- **Debug builds and tests** (`Ui.Options.strict`): `endFrame` returns `error.DuplicateId`, `Ui.duplicate()` names the label, and `zui.run`
  ends with the reason in the log.
- **An app that is handed out** (safe, fast and small builds) goes on, and nobody loses their work. *None* of the widgets with that
  id can be used, and zui draws them as disabled, until only one is left. The log hears of each id once (`Ui.takeMistake`).

It depends on what people have: two files called `notes.txt` may never turn up in your tests. So test each list with two equal names.
A gap of one picture stays: a second equal name that comes *before* the first in the very build that takes a click for it gets that click.
No library can close it without a key from the app.

## The button

`ui.button(words, options)` draws a button and returns `true` once per activation.

<!-- snippet: src/ui/docs_test.zig#kinds -->
```zig
fn kindsView(ui: *Ui, _: *Player) void {
    ui.row(.{ .pad = 12, .gap = 8 });
    defer ui.end();
    _ = ui.button("Save", .{ .kind = .primary }); // the one main action
    _ = ui.button("Cancel", .{}); // .normal
    _ = ui.button("Help", .{ .kind = .plain }); // text only, until hovered
    _ = ui.button("Delete", .{ .enabled = false }); // shown, never activates or takes focus
}
```

How it behaves:

- **Pointer.** A left press captures the pointer and shows the pressed colour at once. The click
  counts on release over the same button. Dragging off shows it at rest; dragging back on shows
  it pressed again; a release off it, a cancel from the compositor, or Escape drops the click. A
  press that began somewhere else never activates it.
- **Keyboard.** Tab and Shift+Tab move focus in build order, wrapping at the ends. They skip
  disabled and fully clipped controls.
  Enter activates on key down; Space shows the press and activates on release; key repeats never
  activate. Escape, Tab away or the window losing focus cancels a held Space.
- **Focus ring.** A click focuses the button without a ring; the ring shows once the keyboard is
  used, and hides while the window doesn't have keyboard focus.
- **One activation per click.** Clicks that arrive before a frame are handed out in the order they came,
  across all buttons, one per build.
- **Motion.** Hover fades in over 90 ms and out over 160 ms; the press shows at once and the
  release fades over 140 ms. `Options.motion = false` (reduced motion) jumps to each state.
- **Size.** The label's width plus padding, at least 64 px wide and 36 px tall. A label too long
  for its column is cut with an ellipsis.

## A button in your own renderer

An app that draws with its own renderer and finds its own hits can still have zui's button. The
behaviour is in `src/ui/feel.zig` and the colours are `button.shade`, and neither needs a `Ui`,
fonts or a draw list. `Ui.button` is built on the same two.

<!-- snippet: src/ui/docs_test.zig#own-renderer -->
```zig
/// A round button in an app that finds its own hits and draws with its own renderer.
const RoundButton = struct {
    id: root.Id,
    feel: root.Feel = .{},

    /// Draws it for a frame at `now`; returns whether it needs another.
    fn draw(b: *RoundButton, painter: anytype, holds: root.feel.Holds, now: u64) bool {
        const theme = &root.Theme.dark;
        b.feel.update(holds.on(b.id, true), .of(theme, true), now);
        const shown = b.feel.shown(now);
        const look = root.button.shade(theme.normal, shown);
        painter.circle(18 * (1 - 0.06 * shown.press), look.fill); // it sinks a little when held
        return b.feel.moving(now);
    }
};
```

- `Holds` is which id the pointer is over, which it pressed and which Space holds. `on(id,
  enabled)` gives that control's `Reaction`, with the rules above: one press keeps the pointer,
  and dragging off shows the control at rest.
- `Feel` is the control's state between frames. `update` then `shown` with the frame's one clock
  reading, and draw again while `moving`. `resting` says it can be dropped until it is touched
  again, so a list of thousands keeps only the few in use.
- `Timing.of(theme, motion)` takes the theme's times, or none for reduced motion.
- `shade` takes any `theme.ButtonColors`, so it also suits colours that aren't a `Theme`'s three
  kinds.

The app still decides what a click is (release over the pressed control), and keyboard focus is
`Ui`'s. [tape](https://github.com/fakelozic/tape) draws its round buttons this way, with OpenGL
over a video.

## Typing into a text target

[`Ui.textField`](text-field.md) is a finished text field. For something else that is typed into, draw it
yourself: `Ui.textTarget(key, rect)` makes a place something typed into, as `handle` makes one dragged: a press on it or Tab gives it focus,
and what is typed goes to it. `Ui.typed` gives it out, oldest first:

<!-- snippet: src/ui/docs_test.zig#text-target -->
```zig
fn searchView(ui: *Ui, s: *Search) void {
    ui.column(.{ .pad = 16, .gap = 8 });
    defer ui.end();
    const box = ui.place(240, 32);
    const field = ui.textTarget("query", box); // a press or Tab focuses it
    while (ui.typed(field)) |t| switch (t) {
        .text => |words| if (s.len + words.len <= s.query.len) {
            @memcpy(s.query[s.len..][0..words.len], words);
            s.len += words.len;
        },
        .key => |k| switch (k.key) {
            .backspace => while (s.len > 0) { // one code point; a real field erases a grapheme
                s.len -= 1;
                if (s.query[s.len] & 0xc0 != 0x80) break;
            },
            .enter => s.searched += 1,
            else => {},
        },
    };
    ui.label("{s}{s}", .{ s.query[0..s.len], if (field.focused) "|" else "" }); // a caret, for now
    if (ui.button("Search", .{})) s.searched += 1;
}
```

- **Text** is what the platform committed (`Ui.inputText`: `zui.run` passes on the seat's
  commits, see [input](input.md#typed-text-dead-keys-and-compose)): a letter, an é from a dead
  key, a Compose result, the " " of Space. It is UTF-8, never a control character, and only valid
  until the next frame begins, so copy it.
- **Keys** are the editing keys while the target has focus: Backspace, Delete, the arrows, Home,
  End, Enter and Escape, with their repeats and modifiers. Tab still moves focus. Space types and
  presses nothing, Enter clicks no button, and a press on the target is no click.
- **Once, in order.** Each comes out once, to the target that had focus in the frame on screen
  when it came, even if focus moves before the next frame. Text and keys keep their order with
  each other and with clicks: "a", a click on Send, "b" lets Send see "a" alone. Everything
  waiting for one target comes out in one build.
- **Dropped**, as clicks are: what waits for a target that isn't built any more, or that was built
  and didn't ask, and anything past `typing.Queue`'s 64 items or 4 KiB (more than a frame's worth
  of typing). `inputText` returns false then, and while no text target has focus.

This is typing, not a text field: the app keeps the text and the caret, draws them and moves the
caret. The shortcuts of a text field come as keys too (`.select_all`, `.copy`, `.cut`, `.paste`, `.undo`,
`.redo`), whatever the person's layout; what they do is up to you.

## Theme

`Theme.dark` (the default) and `Theme.light` give every colour, per kind and per state, plus
sizes, radii and timings. `zui.run` takes `.theme`; without one it follows the desktop, also while the app runs:
dark or light, and more contrast. So do motion and fades without `.motion`.

| Desktop | Dark or light | Less motion | More contrast |
|---|---|---|---|
| KDE | its colour scheme | animation speed at "instant" | it has no such switch |
| GNOME, and others with a settings portal | the portal's `color-scheme`; light when nobody chose | `reduced-motion`, or GNOME's `enable-animations` off | `contrast` |

`ZUI_THEME=light` or `dark`, and `ZUI_CONTRAST=more` or `normal`, in the environment are stronger than the desktop.
An app that has `.theme` and `.motion` doesn't ask it at all. Glass goes with more contrast: no desktop has a switch for it alone.

`Theme.of` picks by three separate questions, light or dark, more contrast or not, and glass or not, and
`Ui.setTheme` changes to another theme while the app runs:

<!-- snippet: src/ui/docs_test.zig#theme -->
```zig
/// The person's own choice first, then the desktop's: dark or light, and more contrast, each by itself.
const Look = struct {
    choice: ?bool = null,
    desktop_light: bool = false,
    desktop_strong: bool = false,

    fn theme(l: Look) *const root.Theme {
        return .of(.{ .light = l.choice orelse l.desktop_light, .strong = l.desktop_strong });
    }
};

fn themed(ui: *Ui, look: *const Look) void {
    ui.setTheme(look.theme()); // the next frame is drawn whole in it; nothing happens while it is the same
    ui.column(.{ .pad = 16 });
    defer ui.end();
    ui.heading("Settings");
}
```

- **More contrast** is `theme.stronger()`. Every control gets an edge, of 4.5:1 in zui's own themes, the
  focus ring is wider, and quiet and disabled words are clearer. The fills stay, so white words on an orange button of yours
  are no clearer after it.
- **On glass** ask `.of(.{ .glass = chrome.glassy(&window) })` before each frame: a see-through background, and clearer
  words and edges where an accent isn't enough over any wallpaper. It is solid while nothing blurs
  ([Glass and blur](surfaces.md#glass-and-blur)), in an opaque window as `zui.run`'s, and for someone who asked for more
  contrast. For a theme of your own there is `theme.glass(0.88)`; pick between it and the plain one the same way.
- **What is checked.** On the theme's own background and tracks, tests hold letters to 4.5:1 and what
  tells a control or its state to 3:1 (WCAG AA), in every state, at four scales, and in each frame of
  a slide.
- **A theme of your own** has `theme.faults()`: which words can't be read and which controls can't be found, in every state and
  on the way between them. Put it into a test, or ask it once when a theme is made from somebody's accent colour:

  ```zig
  try std.testing.expectEqual(0, my_theme.faults().len); // `{f}` prints one: primary_label: #ffffff on #ff8000 is 2.52, needs 4.5
  ```

  Another background, or a control you draw yourself, is yours to check: `draw.color.contrast` takes two opaque colours, and
  `color.on(behind)` gives what is seen of a see-through one.
- **Every size and colour is in the theme**, or it is an option of the part that has it, with a default. Change one field of a copy
  (`var mine: Theme = .dark; mine.border_width = 2;`) and everything that has an edge follows. A test changes each of them in turn and
  fails when nothing looks different.
- **The focus ring** lies around a control. Where the window or a clip leaves no room it moves inside,
  with a line of the background next to it, so it is always seen. For a control you draw yourself, call
  `ui.focusRing(rect, radius)` last.

An app with its own loop follows the desktop with `dbus.look.Follow`, as `zui.run` does
([D-Bus](dbus.md#looking-like-the-desktop-whichever-it-is)).

Text comes from `.fonts`, or Inter Medium and Bold without it. The fonts are borrowed: keep them
as long as the window. A theme's `body`, `button` and `heading` each ask for a size and a weight,
and take the nearest face. With a [variable font](text.md#variable-fonts) that can be any weight;
`examples/typography` sets its whole window that way.

## Layout

A `column` or `row` places each child after the last, with padding and a gap, as soon as it is
built, and a column can centre or end-align its children (`.@"align"`). Inside `ui.flex` the same
calls are flexible: the region is sized together when it ends (fit, grow, fixed and percent sizes,
min and max), so a row can give a wrapping `paragraph` what its button leaves, and `custom` draws
anything else in the box it gets. [Layout](layout.md) covers both, and how they mix.

## Testing a view without a window

`zui.ui.testing.Harness` runs a view headless on a CPU canvas: it builds frames, replays only the
damage, and by default checks every frame against a full redraw byte for byte. It sends pointer
and key events, finds a button by its label, and compares pictures with the goldens in
`tests/golden/`:

<!-- snippet: examples/counter/main.zig#counter-test -->
```zig
var h: zui.ui.testing.Harness = undefined;
try h.init(std.testing.allocator, .{ .size = .{ 320, 220 } });
defer h.deinit();
var state: State = .{};
_ = try h.settle(view, &state);

try h.click("Add one");
_ = try h.settle(view, &state);
try std.testing.expectEqual(@as(u32, 1), state.count);

h.tap(.tab, .{});
h.tap(.enter, .{});
_ = try h.settle(view, &state);
try std.testing.expectEqual(@as(u32, 2), state.count);
```

`settle` builds frames until nothing more is needed, stepping the clock 16 ms at a time while
something moves or fades, and straight to the time a view waits for. `Replay` plays a script of timed
events at any frame rate and stops at an exact instant, with a trace if you want one
([motion](motion.md#look-at-one-instant)). `zig build test-ui -Dupdate-goldens=true` rewrites the pictures; look at every
one before committing it.

## Measuring frame pacing

Run `zig build bench-counter -Doptimize=safe` on Linux with Mutter, Bubblewrap and
D-Bus installed. It starts a private headless Mutter with a 1280×800 virtual monitor at 144 Hz.
The benchmark runs the counter's view and Wayland runner. It sends a synthetic click to the UI
every ten frame callbacks, so the button animates between clicks without forcing a redraw.

After 100 warm-up intervals it measures 1,000 intervals and checks the final count. It reports
the callback rate, gaps over 1.5 refresh periods and time in the runner's update, which includes
building the view, painting damaged pixels and submitting the frame. Callbacks measure how
quickly Mutter lets the client draw again. Measuring physical presentation needs a real display.

On an i5-12400F with Mutter 51.2, the same counter ran at 144 callbacks/s with both versions
of the CPU canvas. In two runs per version on the same core, median runner time fell from
0.406–0.413 ms to 0.152–0.161 ms. No interval exceeded 1.5 refresh periods in those runs.
The [full-window measurements](drawing.md#frame-times) cover larger redraws.

## The runner

`zui.run` (in `src/run/`) is the Wayland adapter. It turns the seat's events into `ui.Event`s
(keys by position, so Tab, Enter, Space and Escape work without xkb). `.text = true` is for apps
with text targets: the seat reads the person's layout, dead keys and Compose (libxkbcommon), the
editing keys go by keysym (the keypad's arrows follow Num Lock), and each commit for the window
goes to `Ui.inputText` right after its key. Without it nothing changes and the library is never
loaded. It builds only when the
window is ready for a frame and something changed (the UI asked for a frame, the size or the
scale). It sends only the damaged rectangles. Its tests run the counter on the scripted
compositor: the first frame's pixels, no frame while idle, and a resize.

Checked on a private headless Mutter (tape's window sandbox: `prlimit --core=1:1`, its own
runtime directory and bus) with real pointer and keyboard input: hover, press and hold, click,
drag off, Tab, Enter, Space, Escape, and 10 s idle with no CPU ticks and no wake-ups. It used
3.6 MB resident (safe build).

## Not yet

- Icon buttons and round buttons as bricks: until then `Ui.pressArea` with a `zui.icon` in it.
- A [scroll area](scrolling.md) that lays out widgets by itself, and a size of a widget's own in a flexible region
  ([layout](layout.md#limits)).
- Input methods, for typing Chinese, Japanese and Korean (`text-input-v3`).
- Screen readers (AT-SPI). The ids and roles they will need are already there.
