# Porting an app onto zui

How to move an app that talks to Wayland, D-Bus and fonts by itself onto zui. It is written from
moving lull (a sound player with a window, a floating timer and a tray icon) and tape (a video
player that draws with OpenGL) in December 2026; ryos comes next. The
[changelog](../CHANGELOG.md) lists, layer by layer, where zui behaves differently from the apps'
own copies. Read it alongside this page.

## What lull gave up, and what it kept

| lull had | It uses now |
|---|---|
| its own Wayland wire client, a protocol scanner and the protocol XML files | `zui.wl` and the descriptors zui ships |
| `sys`, `signals`, `spawn`, `private_file`, `sync`, `load`, `log`, `fuzz` | `zui.os` |
| a D-Bus connection and wire code | `zui.dbus` (`Conn`, `Server`, `Tray`) |
| its own TrueType reader, rasteriser and glyph cache | `zui.text` |
| a window with its own buffers, frame callbacks and key repeat | `zui.surface` (`Display`, `Toplevel`, `Loop`) and `zui.input` (`Seat`) |
| a layer-shell timer and a click catcher | `zui.surface.LayerSurface` and `Catcher` |

It kept what is lull: the sound process, the window's layout (`ui.zig`), the ring animation, the
timer's rules, MPRIS. Its source went from about 18,700 lines to 13,500. All of its tests and
end-to-end checks pass unchanged.

## An app that draws on the GPU: what tape moved

zui draws on the CPU and has its own Wayland client. EGL on Wayland needs libwayland's
`wl_display`, so an app that draws with OpenGL, or lets libmpv draw into its context, can't use
`zui.surface` yet: that is the GPU tier of the [plan](archive/PLAN.md). (`zui.gpu` is an
[experiment](concepts/gpu.md) that paints zui's own drawing, not an app's OpenGL.) The rest of zui
doesn't depend on `zui.surface`, so such an app moves in two parts. tape did the first:

| tape had | It uses now |
|---|---|
| `sys`, `signals`, `spawn`, `private_file`, `sync`, the loader, the log, `why` | `zui.os` |
| its own libxkbcommon bindings and key repeat | `zui.input.xkb`, `keymap.Mapped`, `repeat.Repeat` |
| a PNG writer | `zui.draw.png` |
| the Wayland protocol XML files | zui's, through `dep.path` |

It kept its libwayland window, EGL, its painter and its HarfBuzz text. About 1,800 lines of Zig
and 5,800 of protocol XML left tape, and its CPU and memory stayed the same (measured in turn: 15%
of a core and 442 MB playing).

**The protocol files.** A generator of your own can read zui's copies, so there is one set:

```zig
const zui = b.dependency("zui", .{ .target = target, .optimize = optimize });
gen.addFileArg(zui.path("protocols/xdg-shell.xml"));
```

**The keyboard with libwayland.** `zui.input.Seat` takes `zui.wl` messages, but the parts under it
take plain values, so they work with any Wayland client. In the `wl_keyboard` listener:

```zig
.keymap => |e| {
    defer sys.close(e.fd);
    self.repeat.stop(); // a held key's code may mean another key in the new map
    var mapped = zui.input.keymap.Mapped.map(e.format, e.fd, e.size) catch return;
    defer mapped.unmap();
    self.xkb.setKeymap(mapped.text) catch return;
    self.mods = .{}; // the new state has none until the compositor sends them
},
.modifiers => |e| {
    self.xkb.updateMask(e.mods_depressed, e.mods_latched, e.mods_locked, e.group);
    self.mods = self.xkb.mods(e.mods_depressed, e.mods_latched, e.mods_locked, e.group);
},
.repeat_info => |e| self.repeat.setInfo(e.rate, e.delay),
```

On a press, call `repeat.start(code, serial, now)` if `xkb.repeats(code)`; on a release,
`repeat.released(code)`. `repeat.deadline()` says when to wake, and `repeat.due(now)` gives the
code to repeat. Read the key again then (`sym`, `text`): Shift may have been pressed meanwhile.

**Shortcuts by letter.** Don't compare shortcuts with the keysym: on a Russian layout the Q key
gives "й", so tape's Ctrl+Q did nothing there. `KeyEvent.is` does this for apps on `Seat`. Without
it, take the key's Latin label, then its position, then its keysym:

```zig
const label = xkb.label(code, sym);
const shortcut = if (label != 0) label else zui.input.keys.Key.from(code).letter() orelse sym;
```

When typing into a field, check Ctrl before `text`: xkbcommon turns Ctrl with an ASCII letter into a
control character, which `text` leaves out, but Ctrl and the Russian "а" still give "а".

**Failures with the app's own words.** `zui.os.Why(Kind)` takes the app's enum of failures, with
its `Error` set, `err` and `write`. `zui.os.Library` fails with `error.LibraryUnavailable` and
keeps its words in `failure`; a few lines around `get` turn that into the app's own error.

**Children get no descriptors above 2.** `zui.os.spawn` closes the rest unless they are in `keep`.
Look at every place the app starts a program before moving it.

**The app's name on stderr.** `os.log.start` sets it. Lines before that (the folders aren't known
yet, or a command keeps no log) have none unless `main` calls `os.log.setApp("tape")` first.

## Steps, in the order that worked

1. **Add the dependency.** In `build.zig.zon`, `.zui = .{ .path = "../zui" }` while both move,
   then a pinned commit. In `build.zig`, `module.addImport("zui", b.dependency("zui", .{ .target
   = target, .optimize = optimize }).module("zui"))`. Delete the scanner step and the protocol
   files.
2. **Move the OS code first.** Make one `os.Environ` in `main` and pass it down: zui reads no
   global environment, so `Display.init`, `Conn.connectSession` and `spawn` all take it. Most of
   the app compiles again after this step, which keeps the next ones small.
3. **Then D-Bus.** `Conn` doesn't block and doesn't allocate: the app owns its `Buffers`. zui sends
   `Hello` itself; `waitReady` waits for its answer. A tray icon is two objects (`Tray.objects`)
   in a `Server`. Put the app's own objects in the same `Server`: `server.handle` answers every
   method call, with `UnknownObject` for a path it doesn't serve, so a dispatcher of the app's
   own after it never sees a call. See [D-Bus](concepts/dbus.md#a-tray-icon). (v0.0.1 said to
   route calls to `server.handle` first, then to the app's objects; that never reached them.)
4. **Then text.** `text.system` finds the system's fonts (fontconfig's names, without
   fontconfig), and `text.desktop` the ones the person chose for their desktop. Make a `Fonts`, a `GlyphCache` and a `Renderer`. `drawText` paints one line
   straight into a canvas, with the same fit and "…" as a draw list.
5. **Then the windows.** The shape of a zui app is a struct with `handle(m)` (every Wayland
   message) and `update(loop)` (everything else), run by `Loop`:

   ```zig
   pub fn handle(self: *Window, m: wl.Message) !void {
       _ = try self.display.handle(m);
       if (try self.toplevel.handle(m)) |e| switch (e) {
           .configure => self.configured(),
           .close => self.close(),
           .frame, .visible => {},
           else => {},
       };
       if (try self.seat.handle(m)) |e| self.take(e);
   }
   ```

   In `update`, read the app's own descriptors (`loop.ready(slot)`), run key repeats
   (`seat.repeat(now)`), call `surface.check(now)` (it says when the window can't be seen), draw if
   `wantsFrame()`, and set the next wake with `loop.wakeAt`: the earliest of the app's own time,
   `seat.deadline()` and `surface.deadline()`.

## Drawing frames the zui way

There is no app-owned canvas that is copied into a buffer. `begin()` hands out a buffer and the
device rectangles it must redraw (its own damage plus what changed since that buffer was last
shown). Draw each one with the canvas clipped to it, then `present`:

```zig
const frame = try self.toplevel.begin() orelse return;
var c = frame.canvas();
for (frame.redraw.items()) |area| {
    c.clip = area;
    self.ui.draw(&c);
}
try self.toplevel.present(&frame);
```

Say what changed with `surface.damageRect` (a device rectangle) or `damageAll`. lull damages the
ring's box 30 times a second and the timer's pill once a second. Dropping the app's own canvas
took lull's window from three copies of its pixels to two, 3.9 MB to 3.4 MB resident.

Draw the whole UI for each rectangle and let the clip cut it. Everything zui draws is cheap
outside the clip, so this costs little, and the app needs no list of what lies where.

## Things that caught us

- **A box's border replaces its fill** inside the border's band (CSS does the same). To put a
  border over a see-through fill, draw the fill box, then a border-only box.
- **Frame callbacks cost wake-ups.** A surface asks for one with every frame by default. lull's
  floating timer changes once a second and must keep under two wake-ups a second in the tray, so
  it sets `.frame_callbacks = false` in its surface options. Then only a free buffer paces it.
- **Memory limits as a scale.** lull's sound process grants the window a number of bytes for
  pixels. The window turns that into its finest scale and calls `surface.setMaxScale` when the
  grant changes. The next frame is drawn at the new scale; the compositor stretches it.
- **Keys by position need no keymap.** `Seat` with `.xkb = false` gives positional keys without
  loading libxkbcommon, enough for an app with a few shortcuts and digits.
- **A tray that comes and goes.** `Tray` reports `.registered` (the watcher answered) and
  `.watcher` (one appeared or went). An app that hides its window into the tray must show it
  again when no watcher is left.
- **Zig names.** A parameter or local named like a function or method in the same scope doesn't
  compile ("shadows declaration"), and two imports with one name are "ambiguous". Renaming as you
  move code is part of the job.

## Checking the port

- Keep the app's own tests and run them after each step. lull's ui tests draw with a test
  painter (`Canvas.init(..., &painter.renderer)`) instead of a window.
- Run the end-to-end checks on private compositors (see `examples/sandbox.sh`): headless Mutter
  for a window, KWin for layer surfaces, a real KDE tray for the tray.
- **Measure old and new back to back, in the same session.** A CPU "regression" after lull's
  port was the machine: the unchanged sound process's CPU had moved by the same amount. Measured
  together, the port used 5.1–5.3% of a core while playing against 5.5% before, with the ring at
  the same 31 fps. Time the parts (update, the app's own work, drawing), not only the total.
