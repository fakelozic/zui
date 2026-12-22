# Architecture

This page is for people (and agents) changing zui. It says how zui is split up, how the build
keeps the parts apart, and the rules every change follows. The full design is in
[PLAN.md](../PLAN.md) §4.

## Layers

zui is a stack of layers. Each one works without the ones above it, so an app can stop at any
level: a command-line tool can use only `os`, and lull's window process can use `surface`, `draw`
and `ui` while keeping its own loop.

```text
 app code
 ─────────────────────────────────────────────────────────────────────
 zui.run        one call opens windows, runs the loop, calls your view   (phase 3a: one
                window on Wayland)
 zui.ui         ids and state, layout, widgets, focus, theme, animation  (phase 3a: the
                core, immediate and flexible layout, button, heading, label,
                paragraph, toggle and segmented control)
 zui.motion     springs, flings, curves, timelines, transforms: maths    (phase 3a: done)
                only, imports nothing
 zui.draw       Color, Rect, the draw list, the CPU canvas               (phase 2: done)
 zui.text       TrueType, rasteriser, glyph cache, measure, wrap         (phase 2: done)
 zui.surface    toplevel, layer, lock, blur, shm buffers, scale, Loop    (phase 2: done;
                popups in phase 4)
 zui.input      seat, pointer, keyboard, key repeat, cursor shapes,      (phase 2: done)
                clipboard
 zui.wl         own wire client, one scanner, protocol XMLs              (phase 1: done)
 zui.desktop    theme sources, icon themes, .desktop files, images       (phase 5)
 zui.dbus       wire, connection, tray, menus, MPRIS, notifications      (phase 5; wire,
                connection, portal theme, tray and menus done early)
 zui.os         sys, signals, spawn, private files, sync, why, load, log (phase 1: done)
```

## Module map

| Module | Root | Imports | What is in it |
|---|---|---|---|
| `os` | `src/os/root.zig` | (none; `build_options` for the fuzz rounds) | `sys` (system calls, `Path`, `Environ`, file versions, clocks, `poll`), `signals`, `spawn`, `private_file`, `sync` (`Mutex`, `Queue`), `crew` (`Crew`: helper threads for a large piece of work), `why` (`Why`), `load` (`Library`), `log`, `fuzz` |
| `dbus` | `src/dbus/root.zig` | `os` | the D-Bus wire format and connection, the bus helpers, the portal's theme, the tray item with its menu, a fake bus for tests |
| `wl` | `src/wl/root.zig` | `os` | the Wayland wire client, interface descriptors, zui's generated protocols, `Globals`, a fake compositor for tests |
| `draw` | `src/draw/root.zig` | (none) | colours, geometry, the draw list, damage, the CPU canvas, PNG and goldens |
| `text` | `src/text/root.zig` | `os`, `draw` | fonts (static and variable), system fonts mapped from disk (`text.system`), the desktop's own fonts (`text.desktop`; the two are the only use of `os`), the glyph cache, measure, wrap, the "…" cut |
| `surface` | `src/surface/root.zig` | `os`, `wl`, `draw` | `Display` and outputs, `Surface`, `Toplevel`, `Chrome` (the frame of a window without a title bar), layer surfaces and the catcher, `Lock`, shm buffers, `Loop`, a scripted compositor for tests |
| `input` | `src/input/root.zig` | `os`, `wl` | `Seat`, pointer frames, keyboard (positional and xkb), key repeat, cursor shapes, the clipboard, a scripted seat for tests |
| `motion` | `src/motion/root.zig` | (none) | `Track` (springs, flings, tweens), `Part`, `Timeline`, `Keyframes`, `Clock`, `mix`, `Transform` and `Pose`, `Grip`. Pure functions of state and time: no clock, no memory, no drawing |
| `ui` | `src/ui/root.zig` | `draw`, `text`, `motion` | `Ui` (frames, input, focus, ids and scopes, layout, damage), the button (and its behaviour alone, `feel.zig`, for apps with their own renderer), the theme, fades, motion in a view (`Ui.animate` and the rest), drags, the embedded Inter fonts, the headless test harness with `Replay`. No window or platform code, so it ports as it is |
| `run` | `src/run/root.zig` | `os`, `wl`, `draw`, `text`, `surface`, `input`, `motion`, `ui` | `zui.run`: the Wayland adapter that feeds a `Ui` from the seat and presents its frames |
| `android` | `src/android/root.zig` | `os`, `draw`, `text`, `ui` | `zui.android`: a zui app as an Android app, behind a small Kotlin activity (`src/android/kotlin/`) |
| `zui` | `src/zui.zig` | all of the above | re-exports each layer: `zui.os`, `zui.wl`, ..., `zui.ui`, `zui.Ui`, `zui.run` |

Tools that run at build time live in `tools/`: `doccheck.zig`, `docsnip.zig` and `apidoc.zig` (see
[CONTRIBUTING.md](../CONTRIBUTING.md)).

## How the build enforces the layering

Each layer is its own build module, created in `build.zig` by `ctx.layer(name, imports)`. A
module can `@import` only the modules it is given there, so a layer that reaches upwards (say,
`draw` importing `wl`) is a compile error: "no module named 'wl' available within module ...".
Inside a layer, files import each other by relative path, and a module can't import a file above
its own root folder.

Each layer has its own test step, `zig build test-<layer>`; `zig build test` runs them all, plus
the tools' tests. Apps import one module, `zui`.

## Rules

These come from PLAN.md §3 and the knowledge bank. Every change follows them.

- **Real screens first.** A widget or feature goes in when a real screen needs it: one in lull,
  tape or ryos, or a planned one.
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
  `private_file` counts temporary names, `wl.Conn.open` remembers (atomically) that the inherited
  `WAYLAND_SOCKET` was claimed, and `sys.last` and `Why(K).last` are per thread.
- **Documented.** Every `pub` declaration has a `///` comment and every file a `//!` header
  (`zig build doccheck`). Docs code blocks are copied from compiled examples
  (`zig build docsnip-check`).
- **Zig 0.17.1.** Trust the knowledge bank and the installed std source over memory.

## Where things are recorded

- Big decisions: `docs/decisions/NNNN-*.md`, one short page each.
- Lessons learned while building: the Zig knowledge bank's `lessons.md`, newest first.
- Breaking changes: `CHANGELOG.md`, with migration notes.
