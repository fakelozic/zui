# Getting started

zui is young. This page says what works today and what is coming, so you know what you can
build on. It grows into a full guide as phase 3a's widgets land.

## What it runs on

- **Linux 6.0 or newer** (the kernel Android phones run today), on a Wayland compositor, KDE Plasma (KWin) first. Tested on headless KWin 6.8 and Mutter 51, not yet
  on Hyprland (see [Compositors](compositors.md)). Older kernels aren't supported, and the code doesn't keep
  fallbacks for them.
- **Zig 0.17.1.** At run time, glibc (for `dlopen`) and libxkbcommon if the app uses xkb keys.
- **Android** is next. The layers below the window (`os`, `draw`, `text`, and the rest) build for 64-bit ARM
  Android and pass their tests on a phone (`scripts/android-tests.sh`). `zui.android` runs a zui app as an
  Android app; its guide is the comment at the top of `src/android/root.zig`.
  **Windows** comes once everything works and is stable.

## What works today

Phases 0 to 2 are built and tested, with D-Bus pulled forward from phase 5. Phase 3a has begun:
`zui.run` opens a window for an immediate-mode view, and the first widgets (a button, a heading,
a label, a paragraph, a toggle and a segmented control) work with the mouse and the keyboard, in
placed or [flexible](concepts/layout.md) layout. An app can also open windows and draw into
them itself, as `examples/hello` does.

The first app is `examples/counter`, a count and a button that adds one:

```sh
zig build examples
zig-out/bin/counter                  # inside a Wayland session
ZUI_THEME=light zig-out/bin/counter  # the light theme
zig-out/bin/layout                   # resizable settings, in 0.2.0-dev
zig-out/bin/controls                 # toggles and segmented choices, in 0.2.0-dev
zig build test-ui test-run test-examples
```

`zig-out/bin/typography` is a second one: a specimen of [variable fonts](concepts/text.md#variable-fonts),
with buttons for weight and optical size.

`zig-out/bin/motion` is a third: a selection that slides, a puck to drag and throw, and a card that comes in
part by part. [Motion](concepts/motion.md) explains it, and how to look at any instant of it without a window:

```sh
zig build motion-replay -- --script reversal --at 73 --png .zig-cache/73.png --trace -
```

See [Widgets](concepts/ui.md) for the counter's code, how ids, focus and the button behave, the
theme, and testing a view without a window.

- **`zui.ui`** and **`zui.run`**: the immediate-mode core (frames, input, focus, ids and scopes,
  immediate rows and columns, automatic damage), buttons, headings, labels,
  dark and light themes, a headless test harness with goldens, and the Wayland runner. See
  [Widgets](concepts/ui.md). The development checkout adds [flexible layout](concepts/layout.md),
  wrapping paragraphs, [toggles and segmented choices](concepts/controls.md).

- **`zui.motion`**: springs that can turn round half way, flings, timelines, keyframes and 2D transforms,
  as maths that any renderer and loop can use. See [Motion](concepts/motion.md).
- **`zui.os`**, the operating-system layer: Linux system calls, stop signals as a descriptor for
  `poll`, starting programs (pipes, process groups, an exit descriptor; other descriptors are
  closed in the child), private files, a futex lock, a queue that wakes `poll`, error words
  (`Why`), loading C libraries with `dlopen`, and a JSON-lines logger. A command-line tool can use
  this layer alone.
- **`zui.wl`**: zui's own Wayland wire client with 11 protocols, and a build helper that adds an
  app's own protocols on the same connection. See [Protocols](concepts/protocols.md).
- **`zui.draw`** and **`zui.text`** provide a CPU canvas with squircle boxes, shadows, gradients
  and glass, damage tracking, golden-image tests and TrueType text with a glyph cache.
  Wrapping and ellipsis cuts keep each grapheme cluster together. See
  [Pixels](concepts/pixels.md), [Drawing](concepts/drawing.md) and [Text](concepts/text.md).
- **`zui.surface`**: windows, layer surfaces (bars, overlays, the invisible input catcher), session
  lock surfaces, shared-memory buffers with buffer age, fractional scale, frame pacing, blur, and
  `Loop`. See [Surfaces](concepts/surfaces.md) and [The loop](concepts/loop.md).
- **`zui.input`**: the seat, pointer frames and drags, scrolling, keys by position or through xkb,
  key repeat, cursor shapes. See [Input](concepts/input.md).
- **`zui.dbus`**: the session bus without libdbus, the portal's light or dark theme, and a tray icon
  with a menu. See [D-Bus](concepts/dbus.md).
- **The checks:** `scripts/check.sh` (formatting, tests with a minimum count, a ReleaseSafe
  build, ThreadSanitizer, the doc-comment check, the snippet check, the API index check and the API docs
  build).

What isn't verified yet: real compositors were tried only headless and sandboxed (see
[Compositors](compositors.md)), and `examples/hello` is still over its 3 MB memory budget (3.2 MB; libc and the loader take
1.5 MB of it); `examples/counter` uses 3.6 MB. On Mutter, which draws no title bars, zui's
windows have none yet.

## Coming next

| Phase | What you get |
|---|---|
| 3a | The rest of the widgets, the portal's theme: a window with working controls in about 40 lines (`zui.run`, the button and [flexible layout](concepts/layout.md) are here) |
| 3b | The settings kit: rows, sidebars, card grids, lists |
| 4 | Text fields, popups, menus, dialogs |

PLAN.md §6 lists every phase.

## Adding zui to an app

Start in an empty project folder with `zig init`, or use an existing app. This release
includes the widgets, motion and `zui.run`. Read `zui.version` to see the linked version.

```sh
zig fetch --save "git+https://github.com/fakelozic/zui#v0.1.0"
```

This adds `.zui` with a `.url` and a `.hash` to your `build.zig.zon`, and Zig checks the hash on
every build. Zig 0.17 unpacks dependencies into `zig-pkg/` in your project, so add that folder to
your `.gitignore`. To pin a commit instead of a release, give its full 64-digit id: zui's git
objects use SHA-256, and a short id fails with "ref not found".

The [flexible layout example](concepts/layout.md) requires the development checkout.
To work on the app and zui together, replace the entire `.zui`
entry under `.dependencies` with `.zui = .{ .path = "../zui" }` if the checkout is next to
your app. Don't run `zig fetch --save` over a `.path` entry. Zig 0.17.1
writes the URL into `.path`. Edit `.url` and `.hash` by hand instead, taking the hash from
`zig fetch <url>`.

For a fresh app, replace `build.zig` with the following file. For an existing app, add the
dependency and the import to your executable's module. zui links libc for `dlopen`.

<!-- snippet: tests/consumer.zig#consumer -->
```zig
const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const zui = b.dependency("zui", .{ .target = target, .optimize = optimize });
    const exe = b.addExecutable(.{
        .name = "counter",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "zui", .module = zui.module("zui") }},
        }),
    });
    b.installArtifact(exe);
}
```

Copy [the counter source](../examples/counter/main.zig) into `src/main.zig` and run
`zig build`. Start `zig-out/bin/counter` in a Wayland session. The build itself needs no display.

## The environment

zui reads no global environment. Take it in `main` and pass it down as a `zui.os.Environ`:
`.of(init.environ)` from `std.process.Init.Minimal`, or `.of(init.minimal.environ)` from
`std.process.Init`. Anything that needs a variable (starting a program, finding the log folder)
takes it as an argument. [Memory](concepts/memory.md) says why.
