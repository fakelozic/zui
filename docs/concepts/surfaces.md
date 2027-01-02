# Surfaces

A surface is a rectangle of pixels the compositor shows: a window, a panel, a lock screen. This
page says how zui's `surface` layer connects to the compositor, follows the monitors, opens a
window, and draws into it without wasting work. The code is in `src/surface/`. How the loop
around it runs is on its own page: [The loop](loop.md).

## The pieces

- **`Display`** is the connection plus what every surface needs from it: the globals (the
  compositor, shared memory, the shells, the scale and blur managers), the outputs (monitors),
  and the answer to the compositor's pings.
- **`Output`** is one monitor: its name ("DP-1"), position, logical size, mode and scale.
- **`Surface`** is what every role shares: one `wl_surface` with its buffers, scale, damage and
  frame pacing.
- **`Toplevel`** is a window (`xdg_toplevel`). It owns a `Surface`.
- **`LayerSurface`** is a panel, wallpaper or overlay (`wlr-layer-shell`). **`layer.Set`** puts
  one on every output, and **`Catcher`** is an invisible one that only takes input.
- **`Chrome`** is the frame of a window without a title bar: round corners, blur, resizing edges.
- **`Popup`** is a small window that belongs to another: a menu or a tip ([below](#popups)).
- **`Lock`** is the session lock, with a **`LockSurface`** on every output.
- **`shm.Pool`** is a few buffers in one shared-memory pool, with release tracking and buffer
  age.
- **`Loop`** polls the socket, the app's own descriptors and the next deadline.
- **`testing.Compositor`** is a scripted compositor for tests (see the end of this page).

## Connecting

<!-- snippet: src/surface/docs_test.zig#connect -->
```zig
var display: surface.Display = undefined;
try display.init(environ); // connects, binds the globals, learns the outputs
defer display.deinit();
```

`Display.init` connects the way libwayland does (`WAYLAND_SOCKET`, then `WAYLAND_DISPLAY` in
`XDG_RUNTIME_DIR`). It takes a `zui.os.Environ` (`.of(init.environ)` in `main`), which must
outlive the display: it borrows the activation token from it.
Then it waits for the compositor twice, a few milliseconds in all:

1. The first roundtrip collects the globals. Each one is bound at the newest version zui knows,
   within a range. Only `wl_compositor` and `wl_shm`
   are required; without them `init` fails with `error.Missing`. Every other global is 0 when
   the compositor lacks it, and the code that needs it checks. A desktop from before zui's time fails with
   `error.TooOld` ([which ones](../compositors.md#desktops-that-are-too-old)); `display.globals.tooOld()` says what was too old.
2. The second roundtrip brings each output's description, the blur capability and the first
   ping. Outputs described here count as there from the start.

Set the display up in place and don't move it afterwards: surfaces keep a pointer to it.

## Every message goes to everyone

There are no callbacks. The app reads each message once and hands it to the display and to
each of its surfaces. Each one's `handle(m)` takes what is its own and returns null for the
rest, so an app with a panel per monitor just loops over them. This is the whole app of the
examples on this page:

<!-- snippet: src/surface/docs_test.zig#app -->
```zig
/// A window with one rounded box on it. It draws only when a frame is wanted, and only what the
/// buffer it was given must redraw.
const App = struct {
    display: *surface.Display,
    window: surface.Toplevel = undefined,
    background: draw.Color = .hex(0x20242c),
    accent: draw.Color = .hex(0x6aa0ff),
    /// Shows what is behind the window, blurred, while the compositor does that.
    glass: bool = false,
    closing: bool = false,

    /// Every Wayland message: the display's own (outputs, pings), then the window's.
    pub fn handle(app: *App, m: wl.Message) !void {
        if (try app.display.handle(m)) |event| switch (event) {
            // Blur came or went while the window is open: its background is another now (`update`).
            .blur => if (app.glass) app.window.surface.damageAll(),
            else => {},
        };
        if (try app.window.handle(m)) |event| switch (event) {
            .close => app.closing = true,
            // configure, scale, frame, visible: `wantsFrame` already knows what they mean.
            else => {},
        };
    }

    /// After every message is handled: draw if a frame is wanted, then say when to wake.
    pub fn update(app: *App, loop: *surface.Loop) !void {
        if (app.closing) return loop.stop();
        _ = app.window.surface.check(os.sys.monoNs()); // `.visible = false` once frames stop
        if (app.window.wantsFrame()) {
            if (try app.window.begin()) |frame| {
                var canvas = frame.canvas(); // logical pixels in, device pixels out
                // Without blur, what is behind would show sharp through the text: solid then.
                const background = if (app.glass and app.display.blur) app.background.withAlpha(0.88) else app.background;
                for (frame.redraw.items()) |dirty| {
                    canvas.clip = dirty;
                    canvas.clear(dirty, background);
                    canvas.box(.{ .x = 16, .y = 16, .w = 120, .h = 40 }, .{ .radius = 10, .fill = app.accent });
                }
                try app.window.present(&frame); // asks for the next frame callback too
            }
        }
        loop.wakeAt(app.window.surface.deadline()); // when to check again; never without `check` above
    }
};
```

`handle` returns an event only when the app might act on it. A configure, a scale change and
a frame callback are already folded into `wantsFrame`, so most apps ignore them.

## Outputs

<!-- snippet: src/surface/docs_test.zig#outputs -->
```zig
const screen = display.outputNamed("DP-1") orelse &display.outputs()[0];
// screen.width × screen.height: its logical size; screen.scale: its whole scale;
// screen.id: the `wl_output` a layer or lock surface is put on.
```

An output's name comes from `wl_output` version 4 or `xdg_output` version 2; its logical size
from `xdg_output` (without it, the mode divided by the whole scale). The display keeps up to 16.

Monitors come and go while the app runs. `Display.handle` says so:

<!-- snippet: src/surface/docs_test.zig#output-events -->
```zig
if (try display.handle(m)) |event| switch (event) {
    .output_added => |id| {
        const o = display.output(id).?; // fully described: name, size, scale
        @memcpy(names[count][0..o.name().len], o.name());
        count += 1;
    },
    .output_bound => {}, // bound, description still coming (a lock covers it now)
    .output_changed => {}, // a new mode, scale or position
    .output_removed => |gone| {
        _ = gone.name(); // its last description; put surfaces on it away
        removed += 1;
    },
    .blur => {}, // the compositor switched blur on or off
};
```

- `output_bound` comes first, as soon as zui binds the new output's `wl_output`; its name and
  size aren't known yet. Only a lock needs it (`Lock.displayEvent` covers the output then, so a
  monitor plugged in while locked never shows the desktop); everything else waits for
  `output_added`.
- `output_added` comes once the new output is fully described. That is one exchange after the
  compositor announces it, because the description answers zui's `bind`.
- `output_removed` carries the output's last description; its objects are already released.
  Take down whatever was on it: a layer surface there gets `closed`, and a lock surface must be
  destroyed. It comes for every output that was bound, so also for one pulled out before its
  description arrived: then only `output_bound` came before it, and its name may be empty.
  An app that waits for `output_added` checks `gone.announced` and ignores the others (a count
  of outputs, or a lookup with `.?`, would otherwise go wrong).

## A window

<!-- snippet: src/surface/docs_test.zig#start -->
```zig
try app.window.init(&display, .{ .title = "Hello", .app_id = "org.example.hello", .size = .{ 320, 200 } });
defer app.window.deinit();
var loop = surface.Loop.init(&display.conn);
```

`Toplevel.init` makes the window and commits it without a buffer. Nothing shows until the
first frame. The compositor answers with a **configure**, in two parts:

1. `xdg_toplevel.configure` proposes a size and states (maximized, tiled, activated...).
2. `xdg_surface.configure` says "apply it". zui applies the proposal, acks it, and the next
   commit answers it.

A proposed size of 0 leaves the size to the app: zui keeps the current size, the size the
window last floated at when it comes back from maximized or full screen, or the starting one.
The result stays within `min_size` and `max_size`.

### The window and its shadow

Every size xdg-shell gives or takes is the **window's**: the configure's, `min_size` and
`max_size`. A window that draws its own shadow needs a surface bigger than the window, with the
window inside it. Say how much room the shadow needs with `margin`, per edge:

<!-- snippet: src/surface/docs_test.zig#margin -->
```zig
// The window is 320×200; while it floats, the surface has room around it for a shadow
// (more below, where the shadow falls). Sizes from the compositor are the window's.
try app.window.init(&display, .{
    .size = .{ 320, 200 },
    .margin = .{ .left = 24, .top = 20, .right = 24, .bottom = 28 },
    .surface = .{ .format = .argb8888 },
});
defer app.window.deinit();
```

While the window floats, its surface is the window plus the margin, and zui tells the compositor
where the window is in it (the window geometry), so the compositor places, snaps and sizes the
window by its visible edge. Maximized, full screen or tiled, the window fills the surface and
the margin is 0. `size()` is the surface (what you draw), `windowSize()` the window, and
`windowRect()` where the window sits in the surface:

<!-- snippet: src/surface/docs_test.zig#margin-draw -->
```zig
const window = app.window.windowRect(); // x, y, w, h in the surface: draw the window here
```

`setMargin` changes the margin later. This is what GTK4 does. zui v0.0.1 took the configured size
for the surface, so a window with a margin came out smaller by the margin; the scripted compositor
now reports a window geometry that sticks out of its surface.

Other things the window does:

- **Decorations.** zui asks for a server-side title bar (`xdg-decoration`). The compositor has
  the last word: read `window.decorations` after the first configure. Without the protocol
  (Mutter) it is `.client`, and the app draws its own frame: a `margin` for its shadow, then
  `move`, `resize` and `showMenu`. Or no title bar at all, on any compositor: `Chrome`
  ([below](#a-window-without-a-title-bar)). See [Compositors](../compositors.md). A geometry sent once
  stays with the compositor until it is sent again, so once a window has had a margin, zui
  sends the whole surface as its geometry while it has none.
- **States.** `window.states` has maximized, full screen, resizing, activated, tiled and
  suspended. A suspended window (minimised, on another workspace) wants no frames.
- **Close.** `.close` means the person asked; the window stays open until the app destroys it.
- **Activation.** The token a launcher passes in `XDG_ACTIVATION_TOKEN` lets the first window
  come to the front, once. `requestToken` asks for a new one, to start another app.

## Drawing a frame

<!-- snippet: src/surface/docs_test.zig#run -->
```zig
try loop.run(&app); // dispatch, update, wait; until `stop`
```

Each pass of the app's update asks `wantsFrame()`. It is true when the surface is configured,
the compositor is ready for a frame, and there is something to draw: damage, an animation, or
a configure to answer. Then:

1. `begin()` hands back a buffer (`Frame`) sized for the current size and scale, and
   `frame.redraw`: what this buffer must redraw before it is shown.
2. The app redraws exactly that, through `frame.canvas()`. Logical pixels go in; the canvas
   draws device pixels (see [Pixels](pixels.md) and [Drawing](drawing.md)).
3. `present(&frame)` asks for a frame callback, attaches the buffer, damages what changed, and
   commits.

`begin` returns null when a frame callback is still out or every buffer is busy. Nothing is
lost: the callback or the buffer's release arrives as a message and wakes the loop.

If drawing fails halfway (an allocation in the draw list), drop the frame and try again later:
until `present`, the next `begin` asks for the same redraw, so no pixel is left stale. A frame's pixels are the app's until `present`, the next `begin` or `deinit`.

## A whole program

`examples/hello` is a complete app: a themed window with a heading and a rounded card, drawn
with `draw` and `text`. Its `main` is the pieces above in order:

<!-- snippet: examples/hello/main.zig#hello-main -->
```zig
var display: surface.Display = undefined;
try display.init(.of(init.environ));
defer display.deinit();
var app: App = .{ .display = &display, .theme = .pick(init.environ), .fonts = &fonts, .renderer = &renderer, .scene = &scene };
try app.window.init(&display, .{ .title = "Hello", .app_id = "org.zui.hello", .size = .{ 360, 180 } });
defer app.window.deinit();
var loop = surface.Loop.init(&display.conn);
try loop.run(&app);
```

`zig build examples` builds it, and `examples/probe`, into `zig-out/bin`. The probe is a smoke
test for a real compositor: it prints what the compositor offers, then opens a window, a bar on
every output and a catcher, and says whether each one was configured, drawn and shown.
`examples/sandbox.sh mutter|kwin|ryo-cage OUT_DIR COMMAND` runs one of them next to a private headless
compositor, away from the desktop you are using.

## Buffers and buffer age

A surface draws into a `shm.Pool`: two buffers by default, up to four, one after another in a
single shared-memory file. Two is the least: KWin keeps the buffer on screen until a later
commit replaces it, so a window with one buffer would have nothing to draw the next frame into. Its pages cost nothing until drawn on, so a buffer that is never
needed costs nothing either. A resize or a new scale makes new buffers.

The compositor reads a buffer until it releases it, so the app draws into another one. That
buffer last showed an older frame, so redrawing only this frame's changes would leave the
frames in between missing. zui remembers what changed since each buffer was last shown
(`draw.BufferAge`) and hands it back as `frame.redraw`:

- A fresh buffer is drawn whole.
- Of the free buffers, `begin` picks the one with the least to catch up on.
- Damage sent to the compositor is only this frame's change; `frame.redraw` may be larger.

Mark changes with `surface.damageRect`, `damageRegion` or `damageAll` (a theme change). A
resize or a scale change damages everything by itself.

`damageChange(&out.change, edges)` marks what a `Ui` frame changed, and where a list scrolled, `begin`
moves the pixels that only went up or down ([Scrolling](drawing.md#scrolling)). `frame.redraw` is
then what is left to draw.

### A frame painted by somebody else

A frame can come from elsewhere, such as [the graphics card](gpu.md): a `wl_buffer` that isn't the surface's own. `zui.run` does all of this for
an app with `.card`; by hand it is three calls.

```zig
const loan = try window.surface.lend() orelse return; // null whenever `begin` would be
// Somebody paints `loan.changed` (or everything, `loan.all`) at `loan.width` × `loan.height` and `loan.scale`. Then:
_ = try window.show(&loan, buffer, room);
// Or, if it won't come: window.surface.takeBack(&loan);
```

Until `show` or `takeBack` no other frame is begun, and what changes meanwhile is for the next one. `show` says false, and shows nothing, when the window has another
size by then. `room` is how large the buffer is, and may be more than the window: a viewport shows the corner. After `show` the surface's own buffers are
given back; `begin` makes new ones when the processor paints again. `surface.dmabuf` makes a `wl_buffer` of a picture in the card's memory, and says which
layouts the compositor takes (`Takes`).

## Scale

With `wp_fractional_scale_v1` and `wp_viewporter`, a surface draws at the scale the compositor
prefers, in 120ths (1.25× is 150), and the viewport shows the buffer at the logical size. The
buffer scale stays 1. Without them, the whole-number scale (`wl_surface.preferred_buffer_scale`,
`wl_compositor` version 6) is used, and the buffer is the logical size times it.

- The scale drawn at is kept between `Options.min_scale` and `max_scale` (0.5× and 3× by
  default). Past the finest one the compositor stretches the buffer. Without a viewport the
  scale is whole: `max_scale` rounds down, never below 1×.
- `surface.setMaxScale(per120)` changes the finest scale later and keeps what the compositor
  said, so raising it again goes straight back to the compositor's scale. lull lowers it to keep
  its two buffers within the memory the sound process grants, and raises it when the grant
  grows. A change that moves the scale drawn at redraws the next frame whole.
- The whole scale is kept even when fractional scaling is offered: the fractional one may
  never be sent (lull).
- A compositor older than `wl_compositor` version 6 (GNOME 43's Mutter, for one) never says a
  preferred scale. Then the whole scale is the largest scale of the outputs the surface is on,
  from `wl_surface.enter` and `leave` and each output's `scale`, as GTK and Qt do. It is 1 until
  the first `enter`. This needs every message passed to `display.handle` as well as to the
  surface, as the examples do.
- A changed scale comes as `.scale` and damages the whole surface.

## Frame pacing and the unseen rule

Every `present` asks for a frame callback, and the next frame waits for it. So a surface draws
at most once per refresh, and not at all while the compositor isn't showing it. Two
exceptions:

- A **configure** is answered at once, callback or not: the compositor waits for that commit.
  That frame keeps the callback still out instead of asking for another, so a surface never has
  more than one. KWin, Mutter and wlroots answer every callback asked for since their last repaint
  together, so the old one comes when a new one would. Asking for a new one each time cost one of
  the connection's 512 ids per frame until the compositor answered: virtual KWin answers none and
  sends a configure for every pointer event of a resize, and zui ran out of ids within a second.
- An **animation** (`surface.animate(true)`) wants a frame after every callback, damaged or
  not. `commit(true)` asks for a callback without a new buffer.

A surface that only changes on its own slow clock (a clock's seconds, lull's floating timer) can
set `Options.frame_callbacks = false`. Each callback wakes the app once more: for lull's glass
in the tray that was 3 wake-ups a second instead of 2. Then `begin` waits only for a free buffer,
nothing paces the frames, the surface is never unseen and `animate` keeps nothing coming. Keep
callbacks on for anything that animates.

Compositors may stop sending frame callbacks to a window nobody can see (lull's window relies on
this). If
an asked-for callback is late by `unseen_ns` (one second), the surface counts as unseen and
says `.visible = false`, once. Stop animating then. The callback's arrival says `.visible =
true`. `surface.deadline()` is when to check next; pass it to `loop.wakeAt`, which the example
above does. A toplevel's suspended state says the same thing earlier, with a configure:
`window.visible()` combines both.

The deadline stays in the past until `surface.check(now)` has run, so call `check` before you pass
`deadline()` on, on every pass. A loop that wakes for it and never checks spins a core as soon as
a callback is a second late.

### When a picture is for

Give what moves the time `surface.pictureTime(now)`, and not the clock's, once for each picture. An app wakes for each picture a little sooner or later: on a KWin at work by 0.5 ms
for one in twenty and by several for the worst. For a list that rolls 1000 pixels a second that is half a pixel, and 5 for the worst. `pictureTime` goes on by whole steps of
the screen instead, as long as the surface is animated, and only slowly follows the clock. Where the steps don't fit, as on a screen that shows each picture when it
comes, it is the clock. `zui.run` does this by itself. [Measured](motion.md#results) with a real KWin at 60 Hz only.

### Interactive resizing

While the person drags an edge, KWin sends a new size for every report of the mouse: 650 to 800 a second with a mouse of 1,000 Hz, on a screen
of 60. Mutter sends one for each picture of the screen. So zui paints one frame for each picture of the screen: while the compositor says `resizing`, a size waits
for the frame callback, and those that arrive meanwhile give one frame, at the last of them. `Options.pace_resize = false` (`.pace_resize` in
`zui.run`) paints each at once instead. The rest doesn't wait:

- Every other configure is answered at once: the end of the resize (a size still held back is
  shown then, even when the last configure repeats it), maximize, tiling, and one still waiting
  when a resize begins.
- A hidden window (`suspended`) is never paced, and one that comes back is answered at once.
- If callbacks stop, a size waits no longer than the unseen rule (one second), and then each is
  answered at once again.

Measured with a real mouse's pace (1,000 reports a second), safe build, in private desktops with the graphics card, 2027-01-02. Lower is better for the last two:

| | Pictures a second | Processor, ms a second | A size waits, usual |
|---|---:|---:|---:|
| KWin 6.8.4 at 60 Hz, off | 629 to 766 | 340 to 490 | 0.5 ms |
| KWin 6.8.4 at 60 Hz, on | 61 to 63 | 39 to 59 | 16.4 ms |
| Mutter 51 at 120 Hz, off or on | 116 to 120 | 33 to 71 | 0.3 ms |

On KWin it saves seven eighths of the work, and the edge is up to one picture of the screen behind the hand. Mutter sends one size for each
picture by itself, so there the option changes nothing. The last size was shown every time.

### A hidden window gives memory back

A window has two pictures where the compositor keeps the one it shows (KWin). Hidden for five seconds (minimised, on another
workspace, or its callbacks stopped), it gives the memory of the spare one back: half of what it holds in pictures.
`Options.reclaim_hidden_ns` (`.reclaim_hidden_ns` in `zui.run`) says after how long, and null never. It runs in `check`, so an app that
calls `check` and passes `deadline()` to its loop needs nothing more.

- Only a buffer the compositor has released goes, that isn't the last one shown and isn't handed out by `begin`. Only pages wholly
  inside it go, as two buffers can share one.
- `check` then says `Event.resting`, once for each time it is hidden. It is the moment to let go of what is quickly made again. `zui.run`
  drops the pictures it keeps small (`draw.Smaller`, up to 8 MB), and calls `draw.rest`: shadows that are worked out (up to
  4 MB) and the room drawing works in (up to 2 MB for each thread). It gives back the letters too (`GlyphCache.rest`): little for small text,
  3.5 MB with a clock of 300 pixels. All of it comes back by itself with the next picture, in 2 to 3 ms for a page of text, 20 with that clock.
- Coming back sooner cancels it. A frame drawn while hidden starts the time again. Once it rests, a hidden window sleeps without a
  timeout.
- Coming back later, the picture on the screen is copied into the spare one before anything is drawn. The first change is then
  painted as small as it is, however much is in the window.

In a private KWin 6.8.4 with the graphics card, a window full of text, safe build, 2027-01-01. Lower is better in every column; the
time is from the message that the window is seen again to the picture with its first change handed over, the middle of 20 rounds:

| Window | Memory of the app, open | Hidden | First picture back, all painted again | Copied (now) |
|---|---|---|---|---|
| 1920 × 1080 | 17.4 MB | 9.6 MB | 5.2 ms | 3.6 ms |
| 3840 × 2160 | 64.8 MB | 33.4 MB | 15.5 ms | 8.9 ms |

The old picture is on the screen until then, so nothing is black or empty. Mutter and ryo-cage give each buffer back at once, so there zui draws
every frame into the same one, and the second is never touched: nothing to give back, and nothing to copy.

### The second picture is readied in a quiet moment

Where the compositor keeps the picture it shows (KWin), the next one goes into another buffer. If that has nothing in it, or a picture of
another size, all of the window would have to be painted for one small change. So the picture on the screen is copied into it when nothing
else happens: right after the first picture, when a hidden window comes back, and once nothing was drawn for a tenth of a second after a
resize. `check` does the last of these, and `deadline` says when.

The first change after another size, a window full of text in a private KWin 6.8.4 with the graphics card, safe build, 2027-01-01; the middle
of 20, lower is better: 1920 × 1080 6.9 → 0.12 ms, 3840 × 2160 13.3 → 0.18 ms.

### Coming back to a hidden window, and what to look into

What happens today when a hidden window is shown again (switching back from another app, restoring
it, another workspace):

- **The compositor shows it at once.** It still holds the last buffer the window committed, so it
  can show the window before the app does anything. The app draws nothing to appear.
- **The first new frame comes quickly.** `zui.run` builds no frames while the window is suspended
  (`r.window.states.suspended` in `update`), and a surface's frames wait for callbacks, which stop
  while nobody can see it. The configure that shows the window again is answered at once, so stale
  content (an animation's last frame, a clock's old second) shows only until that commit.
- **Nothing is reloaded.** Fonts, the glyph cache, both buffers (after five seconds one,
  `reclaim_hidden_ns`) and the app's state stay in memory. A changed frame copies only its damage.
- **Focus is not visibility.** A window beside the focused one is still seen and keeps animating.
  Pause on `suspended` or the unseen rule (`window.visible()`), never on losing `activated`.
- **Apps outside `zui.run` do this themselves.** lull's window handles `suspended` in its own loop
  (`setVisible`) because it predates `zui.run`. An app moved onto `zui.run` gets it for free
  (see [porting](../porting.md)).

Ideas noted on 2026-12-20:

1. ~~Measure how long the first picture back takes.~~ Done: the table above. Not yet measured on a fractional scale.
2. **Memory pushed out while idle.** Under memory pressure, Linux may move an idle app's pages to
   swap (Fedora compresses them into zram). The first frame back then waits for the glyph cache,
   the fonts and the buffers to come back. Measure under pressure first (a memory-limited cgroup
   and a hog). Only if it shows, weigh a fix: touching the hot memory when the window is shown
   again, or locking a small hot set (`mlock`), against the memory it holds.
3. **One stale frame.** If the measurement in 1 shows the old picture long enough to see (for a
   clock or a progress ring), look at drawing the fresh frame sooner after the window is shown.
   Drawing it ahead of time while hidden is no fix: frames drawn while hidden are wasted work,
   which is what the unseen rule saves.
4. **A ready-made rule for every app.** Check that each app on zui (lull, tape, Folio, tally)
   rests when hidden and comes back without a full reload. Where one does it by hand, move it onto
   `zui.run` or a surface helper, so a new app can't get it wrong.

## Glass and blur

<!-- snippet: src/surface/docs_test.zig#glass -->
```zig
try app.window.init(&display, .{ .size = .{ 320, 200 }, .surface = .{ .format = .argb8888 } });
defer app.window.deinit();
// Blur what is behind the window, whatever its size: the compositor cuts the region to it
// (logical pixels; nothing happens without the protocol).
try app.window.setBlur(&.{.{ 0, 0, 1 << 15, 1 << 15 }});
// `update` paints see-through only while there is blur.
app.glass = true;
```

- **`.argb8888`** makes a see-through surface with premultiplied alpha. The default,
  `.xrgb8888`, is opaque.
- **`setBlur(rects)`** asks the compositor to blur what is behind those rectangles (logical
  pixels), through `ext-background-effect`. Without the protocol it does nothing, and
  `display.blur` says whether the compositor blurs at all. Ask it at every frame, not once: it can
  change while the app runs. `.blur` from `Display.handle` tells you, and all is drawn again with the
  other background then (as `App` [above](#every-message-goes-to-everyone) does). The region stays set meanwhile. It is
  the surface's one region: a second call replaces the first.
- **How see-through.** Over a white desktop, words on a dark window of 0.88 are at 6 : 1 or better on KWin and on ryo-cage,
  which mix colours as numbers. A compositor that mixes light instead, as some do for HDR, lets more through: 3 : 1 for quiet
  words. 0.95 holds there too. A light window is fine at 0.88 on both.
- **Glass shapes in a draw list** (`List.blurRegion`): `draw.replay_mod.blurRegion` gives what
  shows of them, cut by the clips around them, as rectangles, and `surface.rectsOf` converts
  those for `setBlur`. Both fail with `error.NoSpaceLeft` rather than leave a rectangle out.
- Blur works on what is behind the window, not on what the app itself drew under a panel. A
  panel over the app's own words needs a solid background.
- KWin reads the blur region from the window geometry's corner, not the surface's, so
  `Toplevel.setBlur` takes a shadow margin off on KWin only (see
  [Compositors](../compositors.md)).
- **`setInputRegion`**: only these rectangles take pointer and touch input; an empty list
  takes none, so every click goes to what is below. **`setOpaqueRegion`** lets the compositor
  skip what is behind. Both apply at the next commit.

## A bar drawn by the app

GNOME draws no title bar: there a window that brings none can't be moved with the mouse. With `zui.run` one line is enough:

```zig
try zui.run(init, State, &state, .{ .title = "Notes", .bar = zui.parts.windowBar, .view = view });
```

The app then has the same bar on every desktop, and the view begins below it. Dragging the bar moves the window, a double click makes
it as large as the screen and back, the right button opens the desktop's own menu for windows, and the edges resize. Its corners are
round while it floats. The buttons are where the person has them: KDE's and GNOME's setting is read, and followed while the app runs.
GNOME shows only the button to close from the start. In a window that asks something (`parts.dialog`) the bar can still be used.

- **`.frame = .desktop`** beside it leaves the bar to the desktop, and draws it only where there would be none.
- **A name that changes, or more in the bar:** give `.frame = .own` in place of `.bar`, and call `parts.windowBarWith(ui, .{ .title = … })`
  first in the view, outside any `flex`.
- **A bar of your own look:** `src/parts/window_bar.zig` is made from four bricks. `Ui.window` says how the window is and where the
  buttons go, `Ui.windowGrip` is what one takes hold of it by, `Ui.windowButtons` are the buttons, and `Ui.askWindow` asks the window
  to do something. `Ui.keepUsable` keeps what was built so far usable while a dialog is open.
- **No shadow.** The window has a thin line around it. A desktop that draws the edges of its windows itself (`Display.frames`) does it here too.

An app with its own loop calls `Ui.setWindow` before it builds and `Ui.takeWindowAsk` after, and does the rest with `Chrome`:

## A window without a title bar

`Chrome` is what a window needs when the app draws all of it: round corners cut from what the app
painted, blur and the opaque region kept behind that shape, a faint outline, and edges that
resize. Give the window no title bar and a see-through format:

<!-- snippet: src/surface/docs_test.zig#chrome-start -->
```zig
try app.window.init(&display, .{
    .size = .{ 320, 200 },
    .decorations = .client, // no title bar from the compositor
    .surface = .{ .format = .argb8888 }, // the corners are see-through
});
defer app.window.deinit();
```

<!-- snippet: src/surface/docs_test.zig#chrome -->
```zig
/// A window without a title bar: round corners, blur behind them, resized from its edges.
const Frameless = struct {
    window: surface.Toplevel = undefined,
    chrome: surface.Chrome = .{},

    /// A press at (`x`, `y`) of the window. True when it began a resize: the edges come before
    /// anything inside the window. `input.Shape.forEdge(edge)` is the cursor over an edge.
    fn pressed(app: *Frameless, seat: u32, serial: u32, x: f32, y: f32) !bool {
        const edge = app.chrome.edgeAt(&app.window, x, y);
        if (edge == 0) return false;
        try app.window.resize(seat, serial, edge);
        return true;
    }

    fn paint(app: *Frameless) !void {
        // Sends nothing until the size, scale, state or blur changes; then all of it is drawn again.
        if (try app.chrome.blur(&app.window)) app.window.surface.damageAll();
        if (!app.window.wantsFrame()) return;
        const frame = (try app.window.begin()) orelse return;
        const redraw = frame.redraw.items();
        var canvas = frame.canvas();
        for (redraw) |dirty| {
            canvas.clip = dirty;
            canvas.clear(dirty, if (app.chrome.glassy(&app.window)) .hexAlpha(0x20242c, 0.88) else .hex(0x20242c));
        }
        // Last: cuts the corners and draws the outline, inside what was painted.
        app.chrome.finish(&app.window, frame.pixels, frame.width, frame.height, frame.scale, redraw);
        try app.window.present(&frame);
    }
};
```

- **`glassy(window)`** says whether what is behind the window is blurred now: the app wants it
  (`Chrome.glass`, which you may set at any time), the window is `.argb8888`, and the compositor does it. `blur` returns true
  when that changes. Paint the window solid while it isn't.
- **The look** is five fields of `Chrome`: `radius` (10), `exponent` (2^1.25: a little squarer than
  a circle), `outline`, and how far the resizing grips reach (`side`, `corner`). Set them before
  the first frame.
- **Square when it should be.** Maximized, tiled or full screen the window meets the screen's
  edges, so nothing is cut and nothing resizes.
- **The blur follows the drawn curve.** Wayland regions are whole logical pixels and the curve
  isn't, so each row ends where the fewest device pixels go wrong at the current scale.
- **`markOpaque(window, solid)`** tells the compositor what is opaque, for an app that sometimes
  paints every pixel opaque. It leaves the cut corners out: a compositor may skip what lies under
  an opaque region, and would show black there.
- **Its own shape inside.** `draw.corner.band` measures the band between the window's corner and a
  round box in it, and `clearance` how near a point comes to the edge: for a test that nothing
  the app draws is cut.
- **The three buttons.** `Ui.windowButtons` puts minimize, maximize and close into a title bar of your own and says which
  one was clicked. Without a `Ui`, `ui.WindowButtons` says where they are and `ui.window_buttons.draw` paints one. They are
  the same in every app that uses them, and paler while the window isn't in use (`states.activated`). Keep `room()` free
  at the bar's right end.
- It has no shadow and doesn't work with a `margin`. Moving the window is the app's: call
  `window.move` for a press on whatever should drag it.

Some desktops round every window and draw its edge themselves, and say so with `ZUI_EDGES=desktop`. There `Chrome.rounded` is always
false and `finish` leaves the picture as it is, so fill the window to its corners. Nothing in the app
has to ask which desktop it is.

## Layer surfaces: panels and overlays

A layer surface is not a window. It sits on one output, in one of four layers (`background`,
`bottom`, `top`, `overlay`; windows sit between `bottom` and `top`), anchored to the output's
edges. The compositor picks its size and says it in a configure. Mutter has no layer shell, so
`init` fails with `error.NoLayerShell` there.

Most apps want one per monitor. `layer.Set` does that, and follows monitors as they come and go:

<!-- snippet: src/surface/docs_test.zig#panel-start -->
```zig
try app.bars.init(&display, .{
    .layer = .top,
    .namespace = "panel",
    .size = .{ 0, 32 }, // 0: as wide as the output (anchored left and right)
    .anchor = .{ .top = true, .left = true, .right = true },
    .exclusive_zone = 32, // windows keep clear of it
}, null); // null: every output; "DP-1": only that one
defer app.bars.deinit();
```

<!-- snippet: src/surface/docs_test.zig#panel -->
```zig
/// A bar along the top of every monitor, following monitors as they come and go.
const Panel = struct {
    display: *surface.Display,
    bars: surface.layer.Set = undefined,
    color: draw.Color = .hex(0x15171c),
    frames: u32 = 0,

    pub fn handle(app: *Panel, m: wl.Message) !void {
        // A monitor plugged in gets a bar; one pulled out takes its bar with it.
        if (try app.display.handle(m)) |event| _ = try app.bars.displayEvent(event);
        // `closed`: the compositor took that bar away; `bars.fill()` would bring it back.
        _ = try app.bars.handle(m);
    }

    pub fn update(app: *Panel, _: *surface.Loop) !void {
        for (0..app.bars.slots.len) |i| {
            const bar = app.bars.get(i) orelse continue;
            if (!bar.wantsFrame()) continue;
            const frame = try bar.begin() orelse continue;
            var canvas = frame.canvas();
            for (frame.redraw.items()) |dirty| {
                canvas.clip = dirty;
                canvas.clear(dirty, app.color);
            }
            try bar.present(&frame);
            app.frames += 1;
        }
    }
};
```

- **Size.** A size of 0 on an axis takes the output's. It needs anchors on both edges of that
  axis; zui checks this and returns `error.BadSize`, because the compositor would end the
  connection instead. A changed size and anchors are checked together when they are sent (see
  **Changes**).
- **Exclusive zone.** A positive zone keeps that much of the anchored edge clear of windows (a
  panel). -1 stays put over other zones (an overlay, a wallpaper).
- **Keyboard.** `.none`, `.exclusive` (takes every key, for a pop-up or a launcher), or
  `.on_demand` (focused like a window).
- **Namespace.** Compositors match rules on it. KWin keeps "dock" surfaces up during Show
  Desktop and hides the rest (see [Compositors](../compositors.md)).
- **`closed`.** The compositor can take a layer surface away, for example when its output goes.
  The set drops it, and `bars.fill()` brings it back, but not before a second has passed
  (`layer.come_back_ns`, as lull does), so a compositor that closes surfaces on purpose isn't
  fought in a loop. `bars.deadline()` says when: pass it to `Loop.wakeAt` and call `fill` then.
  Once that time has passed it still gives it (so the loop doesn't sleep) until `fill` runs.
- **Changes.** `setMargin`, `setExclusiveZone`, `setKeyboard` and `setLayer` change a surface
  that is up, at its next commit. `setSize` and `setAnchor` only stage; `apply` (or the next
  `present`) sends them as a pair, so a top bar `{0, 32}` can become a left bar `{32, 0}` in
  either order. A bad pair returns `error.BadSize` there, sends nothing and keeps the last good
  size and anchors. A new size brings a configure. A configure that changes nothing (a move) is
  answered at once with a commit and no new frame.
- A `Set` made with an output name (`"DP-1"`) stays on that output only, and puts a surface on
  it again when it comes back.

A single `LayerSurface` works the same way without the set. Give it an `output`, or 0 to let the
compositor pick; it learns where it landed from `wl_surface.enter`.

## The catcher: input without pixels

Some apps need clicks in one place and nowhere else, on a surface they don't draw. lull's glass
catches drags only where its pill is, and ryos's launcher closes on any click outside it. A
`Catcher` is a see-through layer surface over a whole output that takes input only where the
app says:

<!-- snippet: src/surface/docs_test.zig#catcher -->
```zig
var catcher: surface.Catcher = undefined;
try catcher.init(&display, .{ .namespace = "my-app" }); // the overlay layer, all edges
defer catcher.deinit();
try catcher.setRegion(&.{.{ 860, 16, 200, 48 }}); // only this rectangle takes clicks
// In the app's update, after each message has gone to `catcher.handle`:
```

<!-- snippet: src/surface/docs_test.zig#catcher-update -->
```zig
if (catcher.wantsCommit()) try catcher.present(); // one clear pixel, stretched over the output
```

It draws one clear pixel and stretches it over the output with a viewport, so it costs almost
no memory (a full-size buffer would be 8 MB at 1080p). Without a viewporter it falls back to a
full-size buffer it never writes: untouched shared-memory pages stay zero, so clear, and take
memory only once the compositor reads them. An empty region catches nothing, so every click goes to what is below; `null` catches
everywhere.

## Popups

`Popup` is a small window that belongs to a `Toplevel`, a `LayerSurface` or another `Popup` (`xdg_popup`). It may reach
past the edges of the window it belongs to. [Menus and tips](menus.md) are made of it, and most apps need only those.

- **Its place** is a `Place`: next to a rectangle of the window it belongs to. `Place.below` is for a button, `at` for a
  click, `beside` for a row of a menu. Where the screen ends the compositor turns it to the other side, then moves it, then
  makes it lower: `Place.fit` says which of these it may do. `Popup.at` and `Popup.window` say what it became.
- **`grab`** is for a menu: the compositor closes it on a click elsewhere, and its keys come to the popup. It needs the
  serial of the press or key that opened it (`Seat.lastSerial`). A tip has none.
- **`margin`** is room for its shadow, as with a window. Clicks there go to what is below.
- **`.closed`** means that nothing of it is on the screen any more: destroy it. The last one opened goes first; another
  order ends the connection.
- It starts at the scale of the window it belongs to, so its first picture is sharp.

## Locking the screen

`Lock` asks the compositor to lock the session (`ext-session-lock-v1`) and puts a lock surface
on every output. Once the compositor says `locked`, it shows nothing else and sends input
nowhere else until the app unlocks.

An output whose surface can't be made stays blank. If none can be made, `init` fails, but the session may lock all the
same: while `lock.lock` isn't 0, keep handing messages to `handle`, and call `unlock` once `.locked` has come.

<!-- snippet: src/surface/docs_test.zig#locker-start -->
```zig
try app.lock.init(&display, .{}); // asks to lock, and covers every output
defer app.lock.deinit(); // leaves a locked session locked: only `unlock` unlocks
var loop = surface.Loop.init(&display.conn);
_ = try loop.addQueue(&app.answers);
defer app.answers.closeWake();
```

<!-- snippet: src/surface/docs_test.zig#locker -->
```zig
/// A lock screen. The password check runs on a worker thread and pushes its answer to `answers`.
const Locker = struct {
    display: *surface.Display,
    lock: surface.Lock = undefined,
    answers: os.Queue(bool, 4) = .{},
    color: draw.Color = .hex(0x101418),
    done: bool = false,

    /// For `roundtrip`, which passes the messages it reads on to `handle`.
    pub const HandleError = surface.lock.Error || surface.display.Error;

    pub fn handle(app: *Locker, m: wl.Message) HandleError!void {
        // A monitor plugged in while locked is covered at once.
        if (try app.display.handle(m)) |event| _ = try app.lock.displayEvent(event);
        if (try app.lock.handle(m)) |event| switch (event) {
            .locked => {}, // only now is the screen really locked: safe to suspend
            .finished => app.done = true, // refused (another locker), or ended by the compositor
            .surface => {}, // configures and frames: `wantsFrame` knows
        };
    }

    pub fn update(app: *Locker, loop: *surface.Loop) !void {
        if (app.done) return loop.stop();
        // Draw every lock surface, before `locked` too: the compositor may wait for them.
        for (0..app.lock.slots.len) |i| {
            const s = app.lock.get(i) orelse continue;
            if (!s.wantsFrame()) continue;
            const frame = try s.begin() orelse continue;
            var canvas = frame.canvas();
            for (frame.redraw.items()) |dirty| {
                canvas.clip = dirty;
                canvas.clear(dirty, app.color);
            }
            try s.present(&frame);
        }
        if (app.lock.state != .locked) return; // an answer waits in the queue until then
        while (app.answers.pop()) |right| if (right) {
            try app.lock.unlock();
            // The compositor must have it before this process exits, or the session stays locked.
            try app.display.conn.roundtrip(app);
            return loop.stop();
        };
    }
};
```

- **Draw before `locked`.** The compositor may wait for the lock surfaces' first frames before
  it says `locked`, so it never shows an unlocked frame.
- **The size is dictated.** Each lock surface is exactly as big as its output. zui draws at the
  output's scale and keeps the buffer at that size; a wrong size would end the connection.
- **`finished`** before `locked` means refused (another locker holds the session); after it,
  the compositor ended the lock. Either way the lock is already destroyed the right way.
- **New outputs** get a lock surface at once, so a monitor plugged in while locked never shows
  the desktop.
- **Unlocking.** Only `unlock` unlocks, and only after `locked` (`error.NotLocked` before).
  `deinit` on a locked lock leaves the session locked, as when a locker crashes: that is the
  safe side. `deinit` before the answer withdraws the lock only when the compositor's `finished`
  has already arrived; otherwise it leaves it too, because the compositor may already have sent
  `locked`, and withdrawing after that ends the connection. After `unlock`, wait for the
  compositor's answer (`roundtrip`) before exiting.

## Testing without a compositor

`surface.testing.Compositor` runs zui's own wire code as the server end of a socket pair, on a
thread of its own. It plays what surfaces meet: configures, frame callbacks and buffer releases
under a chosen policy (a destroyed surface's callbacks get a `delete_id` and no `done`, as in a
real compositor), preferred scales, outputs coming and going, layer-shell configures and
session lock. It maps the client's buffers, so a test can read the pixels that were shown
(`comp.pixel(id, x, y)`).

It also checks the client, and records each mistake in `problems`: a busy buffer attached
again, a buffer before the first configure was acked, a lock surface of the wrong size. A test
asserts there are none.

Two settings keep tests short and honest:

- `close_after_frames = n` asks a window to close after n frames, so a test can run a plain
  `loop.run(&app)` to its end. Every example on this page runs this way.
- `watchdog_ns` (30 s by default) stops the compositor and shuts its socket down, so a lost
  message fails the test with `error.Closed` instead of hanging it.

## Where the code came from

- `Display`: lull's window and glass (bind by version range, a second roundtrip, then the
  buffered messages), ryos's lock (outputs that come later), tape's KWin check.
- `Surface`: lull's window (scale choice, frame pacing, unseen, damage), lull's glass
  (fractional scale with a viewport, input and blur regions), ryos (whole-scale clamps), tape (a
  failed present must not leave a frame callback that never comes).
- `Toplevel`: lull's window (min and max size, decorations, activation, the suspended state),
  tape's window (the configure applied on `xdg_surface.configure`, the minimum size, the window
  geometry, KWin's blur offset), ryos Settings (a size of 0 keeps the current one).
- `Chrome`: ryos's buzz, glance and tally, which had one file three times; the corner table is
  tally's.
- `shm.Pool`: ryos's `shm.zig`, lull's window and glass buffers; buffer age is new.
- `LayerSurface`, `Set` and `Catcher`: lull's glass (`timer/glass.zig`) and ryos's shell
  (`shell.zig`). `src/surface/layer.zig` lists every fix kept from each.
- `Lock`: ryos's `lock.zig`, with the protocol's rules now kept by the type
  (`src/surface/lock.zig` lists them).
