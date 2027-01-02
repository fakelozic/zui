<h1>
  <img src="docs/brand/logo.svg" width="640" alt="zui">
</h1>

Build native Linux apps in Zig, straight on Wayland. Describe your window in a `view`
function and let `zui.run` handle input, redraws and frame timing. If you already have an
event loop, you can use the [individual modules](docs/architecture.md#module-map) on their own.

zui is made for Linux. To show the same view on Android, use
**[zui-roid](https://github.com/fakelozic/zui-roid)**, a package of its own:
see [Platforms](#platforms).

**[Getting started](docs/getting-started.md)** · [Examples](examples) · [Guides and API](docs/README.md) · [Changelog](CHANGELOG.md)

## Run the counter

Use **Zig 0.17.1** on Linux 7.0 or newer with glibc. Building and testing work without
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

## Building blocks

zui is like Lego: small pieces that are tested and that hold. It is no desktop, no style and no framework that
takes over your app. [What zui is](docs/what-zui-is.md) says what goes in and what doesn't.

- **Bricks:** windows, drawing, letters, motion, buttons, switches, sliders, text fields, menus, tabs, progress bars, scrolling. Take all of
  them as `zui`, or [one layer alone](docs/what-zui-is.md#one-brick-alone).
- **Ready parts**, in `zui.parts`: a dropdown, a row of a settings page, a dialog, a short message with Undo, cards side by side, the bar of a window. They are made only from bricks your app
  has too, so you can copy one and change it.

## Version

This is **0.5.0**. It is not 1.0 yet: a later 0.x version can change the API, and the [changelog](CHANGELOG.md) says how to move. So
[pin a version](docs/getting-started.md#pin-a-version). `zui.version` says which zui your app has in it, and
[what zui can do](docs/features.md) lists everything that is in it.

**Not tested yet:**

- AMD's processors, and AMD's and Intel's graphics. zui was made and measured on one PC with an Intel processor and an NVIDIA card.
- A real touchpad. Scrolling was tried with swipes sent by a program.
- [Painting on the graphics card](docs/concepts/gpu.md) is **experimental**. It is off unless an app asks for it.

## Explore the examples

After `zig build examples`, run an example from `zig-out/bin/`.

| Example | What to try |
|---|---|
| [counter](examples/counter/main.zig) | Change a value, move focus with Tab and [test the view](docs/concepts/ui.md#testing-a-view-without-a-window). |
| [layout](examples/layout/main.zig) | Resize a settings window and watch [flexible regions](docs/concepts/layout.md) share space and wrap text. |
| [controls](examples/controls/main.zig) | Toggle a setting and choose a panel position with the [keyboard or pointer](docs/concepts/controls.md). |
| [icons](examples/icons/main.zig) | Look closely at [icons](docs/concepts/icons.md) at five sizes, and click the star. |
| [notes](examples/notes/main.zig) | Delete a note and take it back, delete all of them, start a backup: [asking and telling](docs/concepts/asking-and-telling.md). |
| [album](examples/album/main.zig) | Add pictures, choose a folder, save a list, each in the desktop's own window: [open and save](docs/concepts/open-and-save.md). |
| [settings](examples/settings/main.zig) | Make a [settings page](docs/concepts/settings-page.md) narrow, and choose a font from a menu. |
| [about](examples/about/main.zig) | Follow a link in the middle of a sentence, in [a text of several looks](docs/concepts/text.md#several-looks-and-links). |
| [list](examples/list/main.zig) | Scroll ten thousand lines with the [wheel, the touchpad or the bar](docs/concepts/scrolling.md). |
| [cards](examples/cards/main.zig) | Look through a thousand albums [side by side](docs/concepts/cards.md), in a wide window and a narrow one. |
| [files](examples/files/main.zig) | Click in a list while [new files come in above](docs/concepts/scrolling.md#rows-that-change-places). |
| [form](examples/form/main.zig) | Type, pick words with the pointer, copy and paste in a [text field](docs/concepts/text-field.md). |
| [login](examples/login/main.zig) | Type a [password](docs/concepts/text-field.md#passwords), show it with the eye, and try to copy it. |
| [menus](examples/menus/main.zig) | Open [menus and tips](docs/concepts/menus.md) that go past the edge of a small window. |
| [names](examples/names/main.zig) | Chinese, Japanese and Korean beside the app's own font: [letters from other fonts](docs/concepts/text.md#letters-from-other-fonts). |
| [typography](examples/typography/main.zig) | Change weight and optical size in a [variable font](docs/concepts/text.md#variable-fonts). |
| [moves](examples/moves/main.zig) | Shuffle cards while they move, and [pull a page closed](docs/concepts/motion.md#there-and-back-again). |
| [motion](examples/motion/main.zig) | Throw a puck, reverse a spring and [replay a frame](docs/concepts/motion.md). |
| [strips](examples/strips/main.zig) | Scroll a million rows in a 4K window that [the desktop moves](docs/concepts/strips.md). |
| [hello](examples/hello/main.zig) | See how to draw into a Wayland window using the [surface API](docs/concepts/surfaces.md). |

## Window options

- **Typing.** Set `.text = true` to load libxkbcommon for keyboard layouts, dead keys and
  Compose, and for the clipboard. [`Ui.textField`](docs/concepts/text-field.md) is a line to type in, and `Ui.textArea` has several. By default,
  `zui.run` handles keys by position. Apps using `input.Seat` directly can enable
  [Compose](docs/concepts/input.md#typed-text-dead-keys-and-compose) with `input.Options.compose`.
- **Resizing.** While an edge is dragged zui paints once per picture of the screen, however many sizes the desktop sends
  ([how](docs/concepts/surfaces.md#interactive-resizing)).
- **Hidden windows** give half of their picture memory back after five seconds. `reclaim_hidden_ns` changes that
  ([how](docs/concepts/surfaces.md#a-hidden-window-gives-memory-back)).

## Platforms

| To make an app for | Depend on |
|---|---|
| **Linux**, on Wayland | zui, this repository |
| **Android** 12 and later | [zui-roid](https://github.com/fakelozic/zui-roid), which brings zui with it |

### Linux

Linux is what zui is made, tested and measured for. It needs Linux 7.0 or newer, glibc and a
Wayland compositor. It draws on the CPU into shared memory, and supports fractional scaling,
layer surfaces, session locks and blur where the compositor provides them. See the
[compositor notes](docs/compositors.md) for KWin, Mutter and Hyprland.

### Android

[zui-roid](https://github.com/fakelozic/zui-roid) shows the `view` you would give to `zui.run`
in an Android app, with touch, insets, the back gesture, haptics and the clipboard. Widgets,
text and drawing are zui's own.

- **Depend on zui-roid alone**, and take the `zui` module from it. A zui of your own beside it
  would have types that don't fit.
- Start with its [README](https://github.com/fakelozic/zui-roid#readme), which has a small app
  with its whole build. The [calculator](https://github.com/fakelozic/zroid-tools/tree/main/apps/calculator)
  is a complete one.
- Android changes and problems belong in that repository. zui has no Android window code, so
  that it can put Linux first ([decision 0006](docs/decisions/0006-android-in-its-own-package.md)).

There is no X11, Windows, macOS or iOS version. [What is missing](docs/missing.md) says what zui doesn't do yet.

## Made with zui

On Linux:

- [RyOS](https://github.com/fakelozic/ryos/tree/main/apps) uses zui in ten standalone
  desktop apps, including Buzz, a file manager with previews, drag and drop and a
  separate Details window. The desktop shell has its own rendering code.
- [Lull](https://github.com/fakelozic/ryos/tree/main/apps/lull), one of them, uses zui for
  its window, floating timer, tray and media keys. The [porting guide](docs/porting.md) walks
  through the migration, which removed about 5,000 lines from the app. Work on the port
  brought full-frame rendering time down from 66 ms to 17.5 ms.
- [tape](https://github.com/fakelozic/tape) uses the OS, keyboard and PNG modules.
  It keeps its own OpenGL window so libmpv can render video into it.

On Android:

- [Calculator](https://github.com/fakelozic/zroid-tools/tree/main/apps/calculator) is a whole
  zui app, through zui-roid.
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
[toolkit survey](docs/archive/research-2026-12-08.md) records the alternatives and memory
measurements behind those choices.

The Wayland client speaks the wire protocol directly. The desktop build needs no
C development packages. Optional libraries such as libxkbcommon load at run time
when a feature needs them. The processor paints. For a large window in which much moves, an app
can have [the graphics card](docs/concepts/gpu.md) paint instead, which is experimental.

## Development

- [Architecture](docs/architecture.md) maps the modules, their imports and the boundary
  between the portable widget layer and each platform.
- [Contributing](CONTRIBUTING.md) explains the test suite, checked snippets and API reference.
- [What is missing](docs/missing.md) lists what zui doesn't do yet, and [what zui can do](docs/features.md)
  what it does.

For a [repeatable measurement report](tools/measure/README.md), run
`zig build measure -Doptimize=safe -- --all --trace`. The default without
`--all` is headless CPU only. Use `-Dmeasure-detail=false` for low-overhead comparisons.
Run `zig build test-measure -Doptimize=safe` to check the measurement tool.

To measure [frame pacing](docs/concepts/ui.md#measuring-frame-pacing), run
`zig build bench-counter -Doptimize=safe`. It uses a private 144 Hz virtual display.
For CPU [drawing times](docs/concepts/drawing.md#frame-times), run
`zig build bench-canvas -Doptimize=safe`. This works without a display.
