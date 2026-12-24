<h1>
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/brand/wordmark-dark.svg">
    <img src="docs/brand/wordmark.svg" width="178" height="68" alt="zui">
  </picture>
</h1>

Build native Wayland apps in Zig. Describe your window in a `view` function and let
`zui.run` handle input, redraws and frame timing. If you already have an event loop,
you can use the [individual modules](docs/architecture.md#module-map) on their own.

**[Getting started](docs/getting-started.md)** · [Examples](examples) · [Guides and API](docs/README.md) · [Changelog](CHANGELOG.md)

## Run the counter

Use **Zig 0.17.1** on Linux 6.0 or newer with glibc. Building and testing work without
a display. To open the window, run the last command in a Wayland session.

```sh
git clone https://github.com/fakelozic/zui
cd zui
zig build examples
./zig-out/bin/counter
```

Click **Add one**, or press Tab and then Enter. The [counter](examples/counter/main.zig)
includes a headless test that drives the same view with both inputs. Run
`zig build test-examples` to try the example tests or `zig build test` for the full suite.

## Choose a version

- **[v0.1.0](https://github.com/fakelozic/zui/tree/v0.1.0)** includes the window runner,
  buttons, labels, rows, columns and motion. Follow the [app setup](docs/getting-started.md#adding-zui-to-an-app)
  to start a project with the release.
- **[0.2.0-dev](CHANGELOG.md)** is the development checkout. It adds flexible layout,
  paragraphs, toggles, segmented controls, desktop fonts, clipboard support and drag and drop.
  Pin a commit if your app uses these features.

Check `zui.version` for the linked version. Before 1.0, minor releases can change the API.
The [migration notes](CHANGELOG.md#breaking) cover the move from v0.0.1 to v0.1.0.

## Explore the examples

After `zig build examples`, run an example from `zig-out/bin/`.

| Example | What to try |
|---|---|
| [counter](examples/counter/main.zig) | Change a value, move focus with Tab and [test the view](docs/concepts/ui.md#testing-a-view-without-a-window). |
| [layout](examples/layout/main.zig) | Resize a settings window and watch [flexible regions](docs/concepts/layout.md) share space and wrap text. |
| [controls](examples/controls/main.zig) | Toggle a setting and choose a panel position with the [keyboard or pointer](docs/concepts/controls.md). |
| [typography](examples/typography/main.zig) | Change weight and optical size in a [variable font](docs/concepts/text.md#variable-fonts). |
| [motion](examples/motion/main.zig) | Throw a puck, reverse a spring and [replay a frame](docs/concepts/motion.md). |
| [hello](examples/hello/main.zig) | See how to draw into a Wayland window using the [surface API](docs/concepts/surfaces.md). |

## Window options

- **Typing.** Set `.text = true` to load libxkbcommon for keyboard layouts, dead keys and
  Compose. Use `Ui.textTarget` and `Ui.typed` for a field you draw yourself. By default,
  `zui.run` handles keys by position. Apps using `input.Seat` directly can enable
  [Compose](docs/concepts/input.md#typed-text-dead-keys-and-compose) with `input.Options.compose`.
- **Wayland experiments.** Use `pace_resize` to group interactive resize events within a frame,
  or `reclaim_hidden_ns` to release spare buffer memory after a window has been hidden for a while.
  Both default to off. See [Surfaces](docs/concepts/surfaces.md#interactive-resizing-experimental)
  for measurements and limitations.

## Platforms

On Linux, zui draws on the CPU into Wayland shared memory. It supports fractional
scaling, layer surfaces, session locks and blur where the compositor provides them.
See the [compositor notes](docs/compositors.md) for KWin, Mutter and Hyprland.

On Android 12 and later, [zui-roid](https://github.com/fakelozic/zui-roid) shows the same view.
It is a package of its own on top of zui, so that zui can put Linux first. See the
[Android calculator](https://github.com/fakelozic/zroid-tools/tree/main/apps/calculator)
for a complete app. The shared GPU renderer and Windows backend are planned.

## Made with zui

- [RyOS](https://github.com/fakelozic/ryos/tree/main/apps) uses zui in six standalone
  desktop apps, including Buzz, a file manager with previews, drag and drop and a
  separate Details window. The desktop shell has its own rendering code.
- [lull](https://github.com/fakelozic/lull) uses zui for its window, floating timer,
  tray and media keys. The [porting guide](docs/porting.md) walks through the migration,
  which removed about 5,000 lines from the app. Work on the port brought full-frame
  rendering time down from 66 ms to 17.5 ms.
- [tape](https://github.com/fakelozic/tape) uses the OS, keyboard and PNG modules.
  It keeps its own OpenGL window so libmpv can render video into it.
- [still](https://github.com/fakelozic/zroid-tools/tree/main/apps/still) uses zui to
  rasterise text and coordinate threads in an Android camera app.
- [Tempo](https://github.com/fakelozic/zroid-tools/tree/main/apps/tempo) uses zui to
  prepare text and icons for a shared GPU atlas in its Android focus timer.

## Why zui exists

lull and tape each had their own OS layer, Wayland scanner, logger and process
management code. Fixes made in one app rarely reached the other. Moving those
parts into a library gave both apps the same tested implementation.

For small windows we wanted low memory use, a sleeping event loop when idle and
direct access to protocols such as layer-shell and background effects. We also
wanted to test rendering without starting a desktop session. The
[toolkit survey](docs/research-2026-12-08.md) records the alternatives and memory
measurements behind those choices.

The Wayland client speaks the wire protocol directly. The desktop build needs no
C development packages. Optional libraries such as libxkbcommon load at run time
when a feature needs them. The [design](PLAN.md) describes the planned GPU path
for video and larger views.

## Development

- [Architecture](docs/architecture.md) maps the modules, their imports and the boundary
  between the portable widget layer and each platform.
- [Contributing](CONTRIBUTING.md) explains the test suite, checked snippets and API reference.
- [Original design](PLAN.md) and [current roadmap](NEXT_PLAN.md) cover the project goals,
  planned features and milestones.

To measure [frame pacing](docs/concepts/ui.md#measuring-frame-pacing), run
`zig build bench-counter -Doptimize=ReleaseSafe`. It uses a private 144 Hz virtual display.
For CPU [drawing times](docs/concepts/drawing.md#frame-times), run
`zig build bench-canvas -Doptimize=ReleaseSafe`. This works without a display.
