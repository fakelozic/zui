# Porting an app onto zui

How to move an app that talks to Wayland, D-Bus and fonts by itself onto zui. It is written from
moving lull (a sound player with a window, a floating timer and a tray icon) in December 2026;
tape and ryos come next. The [changelog](../CHANGELOG.md) lists, layer by layer, where zui
behaves differently from the apps' own copies. Read it alongside this page.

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

## Steps, in the order that worked

1. **Add the dependency.** In `build.zig.zon`, `.zui = .{ .path = "../zui" }` while both move,
   then a pinned commit. In `build.zig`, `module.addImport("zui", b.dependency("zui", .{ .target
   = target, .optimize = optimize }).module("zui"))`. Delete the scanner step and the protocol
   files.
2. **Move the OS code first.** Make one `os.Environ` in `main` and pass it down: zui reads no
   global environment, so `Display.init`, `Conn.connectSession` and `spawn` all take it. Most of
   the app compiles again after this step, which keeps the next ones small.
3. **Then D-Bus.** `Conn` doesn't block and doesn't allocate: the app owns its `Buffers`. zui sends
   `Hello` itself; `waitReady` waits for its answer. A tray icon is a `Server` with a `Tray`
   object. Route method calls to `server.handle` first, then to the app's own objects.
4. **Then text.** `text.system` finds the system's fonts (fontconfig's names, without
   fontconfig). Make a `Fonts`, a `GlyphCache` and a `Renderer`. `drawText` paints one line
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
   (`seat.repeat(now)`), draw if `wantsFrame()`, and set the next wake with `loop.wakeAt`.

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
