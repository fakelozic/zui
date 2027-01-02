# Architecture

Start with [`src/zui.zig`](../src/zui.zig) for the public API and
[`build.zig`](../build.zig) for the import boundaries. The map below describes the current checkout.

## Layers

Choose the highest layer your app needs. A command-line tool can use `zui.os` alone.
A Wayland app can keep its own event loop, or use `zui.run` to manage a single window.

| Responsibility | Entry points |
|---|---|
| Present a view | `zui.run` on Wayland, [zui-roid](https://github.com/fakelozic/zui-roid)'s `exportActivity` on Android |
| Use a ready part | `zui.parts` for a dropdown, a row of a settings page, a dialog, a short message or cards side by side |
| Describe the interface | `zui.Ui` for layout, controls, focus and damage tracking |
| Animate and draw | `zui.motion` for time-based values, `zui.draw` for the CPU canvas and `zui.text` for fonts |
| Manage a Wayland connection | `zui.wl` for protocols, `zui.surface` for windows and buffers, `zui.input` for input and transfers |
| Talk to the system | `zui.os` for Linux services and `zui.dbus` for the session bus |

The view layer has no window-system dependency. Both platform adapters drive it
(zui-roid is a package of its own, see [decision 0006](decisions/0006-android-in-its-own-package.md)),
and the [test harness](concepts/ui.md#testing-a-view-without-a-window) can drive it
without opening a window. [What is missing](missing.md) says what it doesn't do yet.

## Module map

| Module | Root | Imports | What is in it |
|---|---|---|---|
| `os` | `src/os/root.zig` | (none; `build_options` for the fuzz rounds) | `sys` (system calls, `Path`, `Environ`, file versions, clocks, `poll`), `signals`, `spawn`, `private_file`, `zon` (`readable`: ZON from a file, before `std` parses it), `sync` (`Mutex`, `Queue`), `crew` (`Crew`: helper threads for a large piece of work), `why` (`Why`), `load` (`Library`), `utf8` (`first`: one character of bytes that may not be UTF-8), `confine` (locking a process in), `log`, `fuzz` |
| `dbus` | `src/dbus/root.zig` | `os` | the D-Bus wire format and connection, the bus helpers, the portal's theme, how the desktop looks, the tray item with its menu, files for apps in a sandbox, a fake bus for tests |
| `wl` | `src/wl/root.zig` | `os` | the Wayland wire client, interface descriptors, zui's generated protocols, `Globals`, a fake compositor for tests |
| `draw` | `src/draw/root.zig` | `draw_options` (generated) | colours, geometry, the draw list, damage, the CPU canvas, PNG and goldens |
| `text` | `src/text/root.zig` | `os`, `draw` | fonts (static and variable), system fonts mapped from disk (`text.system`), the desktop's own fonts (`text.desktop`; the two are what `text` asks the system for), letters from other fonts (`text.others`), joined words (`text.shape`, with HarfBuzz when it is there) and lines from right to left (`text.bidi`, `text.Line`), PostScript outlines (`cff.zig`), colour emoji (`text.emoji`, `text.colr`), the glyph cache, measure, wrap, the "…" cut |
| `surface` | `src/surface/root.zig` | `os`, `wl`, `draw` | `Display` and outputs, `Surface`, `Toplevel`, `Chrome` (round corners and edges for a window that draws its own frame), `Popup`, layer surfaces and the catcher, `Lock`, shm buffers, `Loop`, a scripted compositor for tests |
| `input` | `src/input/root.zig` | `os`, `wl` | `Seat`, pointer frames, keyboard (positional and xkb), key repeat, cursor shapes, the clipboard, incoming and outgoing drags, a scripted seat for tests |
| `icon` | `src/icon/root.zig` | `os`, `draw` | Icons painted sharp from SVG and PNG files: `Icons` (found and painted once), `Symbol` (the small ones zui brings), `icon.theme` (the themes on this computer), and the SVG reader and painter below them. Nothing imports it; the app hands the pictures to `Ui.image` |
| `gpu` | `src/gpu/root.zig` | `os`, `draw`, `text` | Experimental, used by `run` for an app that asks for it: `Maker` (a draw list as shapes), `Gate` (the check on them), `Card` (EGL and GLES, loaded at run time), `Painter` and `Link` (the process that paints for every app, and an app's line to it). `tools/painter.zig` is that process |
| `motion` | `src/motion/root.zig` | (none) | `Track` (springs, flings, tweens), `Tracks` (the same for a colour or a rectangle), `Part`, `Timeline`, `Keyframes`, `Clock`, `mix`, `Transform` and `Pose`, `Grip`. Pure functions of state and time: no clock, no memory, no drawing |
| `ui` | `src/ui/root.zig` | `draw`, `text`, `motion` | `Ui` (frames, input, focus, ids and scopes, layout, damage), labels, paragraphs, text in several looks with links, toggles, segmented controls, tabs, sliders, progress bars, layers and modals, scrolling, menus and tips, buttons (including standalone behaviour in `feel.zig`, for apps with their own renderer), the theme, fades, motion in a view (`Ui.animate` and the rest), drags, the embedded Inter fonts, the headless test harness with `Replay`. No window or platform code, so it ports as it is |
| `parts` | `src/parts/root.zig` | `draw`, `motion`, `text`, `ui` | Ready parts made from public bricks: `dropdown`, `setting`, `dialog`, `toast`, `grid`, `windowBar`. Nothing imports it ([what zui is](what-zui-is.md#two-boxes)) |
| `run` | `src/run/root.zig` | `os`, `wl`, `draw`, `text`, `surface`, `input`, `motion`, `ui`, `dbus` | `zui.run`: the Wayland adapter that feeds a `Ui` from the seat and presents its frames, and `Popups`, which shows its menus and tips |
| `zui` | `src/zui.zig` | all of the above | re-exports each layer: `zui.os`, `zui.wl`, ..., `zui.ui`, `zui.Ui`, `zui.parts`, `zui.run` |

The drawing, text, UI and run modules also share a [compile-time measurement hook](../src/metrics.zig).
Only an executable root opting into it supplies a recorder. Ordinary applications need no
profiling clock, thread-local storage or presentation protocol. See the [measurement guide](../tools/measure/README.md).

Tools that run at build time live in `tools/`: `scanner.zig` (the Wayland bindings from their XML),
`doccheck.zig`, `docsnip.zig` and `apidoc.zig` (see [CONTRIBUTING.md](../CONTRIBUTING.md)). Beside them
are `bench_canvas.zig`, which times the canvas, and `painter.zig`, the GPU painter's process.

## How the build enforces the layering

Each layer is its own build module, created in `build.zig` by `ctx.layer(name, imports)`. A
module can `@import` only the modules it is given there, so a layer that reaches upwards (say,
`draw` importing `wl`) is a compile error: "no module named 'wl' available within module ...".
Inside a layer, files import each other by relative path, and a module can't import a file above
its own root folder.

`draw`, `text`, `icon` and `gpu` are the engine; `ui`, `parts` and `motion` the UI part. [The engine and the UI part](concepts/engine.md)
says where they meet, and in which of them a fault is repaired.

Inside a layer the same holds without the compiler's help: a file takes what it needs from a smaller one, and doesn't need back what
needs it. Two circles are there on purpose, because they are what makes the calls short:

- **`Ui` and its widgets.** `ui.button("Save", .{})` is a method of `Ui`, and the button needs `Ui`.
- **`List` and `Pen`.** `list.pen(...)` starts a shape in the list, and the pen writes into it.

What a file and the one it needs both use goes into a third one (`ui/types.zig`, `text/face.zig`, `draw/region.zig`).

## Inside `draw`

`src/draw/canvas.zig` has the calls that draw and the buffer they draw into. What they are made of has a file each, and none of them
knows the canvas:

| File | What it does |
|---|---|
| `color.zig`, `geom.zig` | Colours; rectangles and the way from logical to device pixels |
| `many.zig` | Sums written once, for one number or for as many as the processor takes at a time |
| `blend.zig` | Mixes colours and coverage into rows of pixels |
| `shape.zig`, `corners.zig`, `border.zig` | A box with round corners: how much of a pixel lies in it, its corners kept, its edge |
| `shadow.zig`, `gradient.zig`, `picture.zig` | A blurred box as a few square ones, and the masks kept of it; colours that go over into each other; a picture at another size |
| `raster.zig`, `mapping.zig`, `stroke.zig`, `pen.zig` | Paths: filled, put on whole pixels, drawn as lines, and made from curves |
| `list.zig`, `damage.zig`, `shift.zig`, `replay.zig` | What is to be drawn, what of it changed or only moved, and painting that |
| `dither.zig`, `soft.zig`, `glide.zig`, `corner.zig`, `smaller.zig`, `resize.zig`, `png.zig` | Light as dots, how wide a blur is, things that move between pixels, corners in corners, pictures kept small, PNG files |

## Inside `ui`

`src/ui/ui.zig` has what an app calls, with its documentation, and what `Ui` remembers. The work is done beside it:

| File | What it does |
|---|---|
| `types.zig` | What an app says to a `Ui` and hears from it: sizes, places, roles. Only data |
| `state.zig` | What is kept of each widget between frames |
| `hands.zig` | The pointer, the keys and typed text; clicks wait here until a view takes them |
| `focus.zig` | Where the keyboard is: Tab, arrows, and what gets it when a widget goes |
| `frame.zig` | The beginning and the end of a frame |
| `flow.zig`, `flex.zig`, `layout.zig` | Columns and rows, placed at once; boxes sized together; and the arithmetic of those |
| `words.zig`, `rich.zig`, `image.zig` | One line of words; text that wraps, in one look or several, with links; pictures |
| `modal.zig` | A layer that has the window to itself |
| `query.zig` | What is on the screen, for tests |
| `button.zig`, `toggle.zig`, `slider.zig`, … | One widget each |

Each layer has its own test step, `zig build test-<layer>`; `zig build test` runs them all, plus
the tools' tests. Apps import one module, `zui`, or [only the layers they need](what-zui-is.md#one-brick-alone):
each is offered under its name.

## Rules

Every change follows them.

- **Building blocks only.** No desktop, no style, no shell. See [what zui is](what-zui-is.md).
- **Real screens first.** A widget or feature goes in when a real screen of an app needs it.
- **Move code first, then improve it.** Start from the best copy in the apps and keep every fix
  from the others. Each file's `//!` comment says where its code came from.
- **No hidden allocations.** The caller passes the allocator. Steady paths (a frame, a log line, a
  queue push) allocate nothing. See [Memory](concepts/memory.md).
- **No build-time C dependencies.** No `linkSystemLibrary`, nothing that needs a `-devel` package.
  C libraries are loaded at run time with `zui.os.Library` (`dlopen`), only when used.
- **Two ways to run.** `zui.run` owns the loop for simple apps; every lower layer exposes its file
  descriptors and deadlines and never blocks, so an app can keep its own loop.
- **Always dispatch buffered events before an update.**
- **Logical pixels in, device pixels out.** Edges and baselines snap to whole device pixels.
- **No global state an app can't see.** No global environment. The app starts the process-wide
  logger. Its stderr thread starts with it or on the first message, so a stuck stderr never blocks
  a thread that logs. The canvas defaults to shared path scratch and a shared paint cache.
  Apps can supply their own storage for either and can disable the cache. `text` remembers what
  fonts were asked in fixed tables that every face shares. Small private
  state also exists, and is documented where it lives: each `Library(...)` remembers its handle,
  `wl.Conn.open` remembers (atomically) that the inherited
  `WAYLAND_SOCKET` was claimed, and `sys.last` and `Why(K).last` are per thread.
- **Documented.** Every `pub` declaration has a `///` comment and every file a `//!` header
  (`zig build doccheck`). Docs code blocks are copied from compiled examples
  (`zig build docsnip-check`).
- **Zig 0.17.1.** Trust the knowledge bank and the installed std source over memory.

## Where things are recorded

- Big decisions: `docs/decisions/NNNN-*.md`, one short page each.
- Lessons learned while building: the Zig knowledge bank's `lessons.md`, newest first.
- Breaking changes: `CHANGELOG.md`, with migration notes.
