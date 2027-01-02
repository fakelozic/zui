# zui documentation

These guides cover **0.5.0** with Zig 0.17.1. If your app has another version, read the guides of that one.
The [changelog](../CHANGELOG.md) lists API changes and migration steps.

## Start here

| I want to… | Start with |
|---|---|
| Open my first window | [Run the counter](getting-started.md#run-an-example) or [add zui to my build](getting-started.md#adding-zui-to-an-app) |
| Ask something, or say what was done | [Asking and telling](concepts/asking-and-telling.md) |
| Open and save files | [Open and save](concepts/open-and-save.md) |
| Build a settings view | [A settings page](concepts/settings-page.md), [layout](concepts/layout.md) and [controls](concepts/controls.md) |
| Support keyboard layouts and Compose | [Text targets](concepts/ui.md#typing-into-a-text-target) and [typed input](concepts/input.md#typed-text-dead-keys-and-compose) |
| Transfer files or text between apps | [Clipboard](concepts/input.md#the-clipboard), [drag out](concepts/input.md#dragging-files-and-text-into-other-apps) and [accept drops](concepts/input.md#files-and-text-dragged-in) |
| Scroll a list or a page | [Scrolling](concepts/scrolling.md) |
| Show pictures or apps side by side | [Cards](concepts/cards.md) |
| Let people type something in | [Text fields](concepts/text-field.md) |
| Add a search box | [Text fields](concepts/text-field.md) and [search](concepts/find.md) |
| Let people take back what they did | [Undo](concepts/undo.md) |
| Open a menu, or say what a button does | [Menus and tips](concepts/menus.md) |
| Test a view without a display | [Headless harness](concepts/ui.md#testing-a-view-without-a-window) and [motion replay](concepts/motion.md) |
| Draw without widgets, or without a window | [The engine alone](concepts/engine.md#the-engine-alone) |
| Keep my event loop | [Porting an app](porting.md), [surfaces](concepts/surfaces.md) and [event loop](concepts/loop.md) |
| Make an Android app | [zui-roid](https://github.com/fakelozic/zui-roid), a package of its own. zui is for Linux: see [Platforms](../README.md#platforms) |
| Know what belongs in zui, and take one piece alone | [What zui is](what-zui-is.md) |
| Change the library | [What zui is](what-zui-is.md), [architecture](architecture.md), [contributing](../CONTRIBUTING.md), [measuring](measuring.md) and [what is missing](missing.md) |

## Concepts

| Page | About |
|---|---|
| [Memory](concepts/memory.md) | Who allocates, the "no hidden allocations" rule, fixed buffers, the environment |
| [Protocols](concepts/protocols.md) | The Wayland wire client, interface descriptors, adding an app's own protocols |
| [Pixels](concepts/pixels.md) | Logical and device pixels, fractional scale, snapping edges |
| [Drawing](concepts/drawing.md) | The CPU canvas, colours, premultiplied alpha, damage |
| [The engine and the UI part](concepts/engine.md) | The two halves, where they meet, drawing without the UI part, and what each half costs |
| [Text](concepts/text.md) | Font files, variable fonts, the desktop's own fonts, letters from other fonts, emoji, the rasteriser, glyph cache, what the default text tier can't do |
| [Search](concepts/find.md) | Finding things by name, and the line of text people type in |
| [Undo](concepts/undo.md) | Steps back and on, with branches that are never thrown away |
| [Surfaces](concepts/surfaces.md) | The display and its outputs, windows, buffers and buffer age, scale, frame pacing, blur, a window without a title bar, layer surfaces and the catcher, the session lock, the scripted compositor |
| [The loop](concepts/loop.md) | `Loop` or your own `poll`, buffered messages first, bounded reads, deadlines, workers |
| [Input](concepts/input.md) | The seat, pointer frames and drags, scrolling, keys by position or by layout (xkb), key repeat on the loop, cursor shapes, the clipboard |
| [D-Bus](concepts/dbus.md) | The session bus without libdbus, serving an object, the portal's theme, a tray icon with a menu |
| [Widgets](concepts/ui.md) | `Ui` and `zui.run`: the counter app, a frame, ids, keys and scopes, the button, the theme, testing a view without a window |
| [Controls](concepts/controls.md) | Toggles, segmented choices and sliders, keyboard navigation, disabled states, sizing and testing |
| [Asking and telling](concepts/asking-and-telling.md) | Dialogs, short messages with Undo, progress bars, tabs, and layers of your own |
| [Open and save](concepts/open-and-save.md) | The desktop's own window for choosing files and where to save |
| [A settings page](concepts/settings-page.md) | Rows with a name, a note and a control, wide and narrow; dropdowns |
| [Icons](concepts/icons.md) | Small symbols, app icons and the desktop's icon theme, sharp at every size |
| [Text fields](concepts/text-field.md) | A line people type in, or several: picking with the pointer, the clipboard, undo, long text |
| [Cards](concepts/cards.md) | Cards side by side, as many as fit, with the keyboard; and the bricks for a board of your own |
| [Scrolling](concepts/scrolling.md) | A list or page scrolled by the wheel, the touchpad and a bar, and long lists |
| [Menus and tips](concepts/menus.md) | Menus in windows of their own, menus in menus, the right button, tips, what they cost |
| [Motion](concepts/motion.md) | Springs that turn round, cards that come and go, a page that opens and is pulled closed, flings, sequences, transforms, the event's time, reduced motion, replaying one instant, debugging, what it costs |
| [Layout](concepts/layout.md) | Immediate and flexible layout, minimum sizes, alignment, baselines, clipping, hit testing and custom drawing |
| [A list the desktop scrolls](concepts/strips.md) | How a 4K window scrolls at 120 pictures a second, as an example |
| [The GPU painter](concepts/gpu.md) | Experimental: a window painted on the card, through one locked process, and `os.confine` |

## Decisions

One short page per big decision: the context, what was decided, and what follows from it.

| # | Decision |
|---|---|
| [0001](decisions/0001-immediate-mode.md) | The widget layer is immediate mode |
| [0002](decisions/0002-own-wire-client.md) | zui speaks the Wayland wire protocol itself, without libwayland |
| [0003](decisions/0003-licence-mit.md) | zui is MIT-licensed |
| [0004](decisions/0004-interface-descriptors.md) | Each protocol interface is a constant descriptor, so an app's own protocols share zui's connection |
| [0005](decisions/0005-widget-ids.md) | Widget ids are 64-bit hashes of the label in a scope, with a `.key` for changing labels |
| [0006](decisions/0006-android-in-its-own-package.md) | Android is a package of its own, zui-roid, so that zui can put Linux first |
| [0007](decisions/0007-one-locked-painter.md) | One locked process has the card and paints for every app |

## Reference

- **API reference:** `zig build docs` writes it to `zig-out/docs` from the doc comments. Open
  `zig-out/docs/index.html` through a local web server (for example `python3 -m http.server -d
  zig-out/docs`); browsers won't load its WebAssembly from a `file://` page.
- **The API as data:** [motion](api/motion.json), [ui](api/ui.json), [parts](api/parts.json) and [run](api/run.json) list every public
  name of those layers with its signature, fields, doc comment, source line and tested examples, for
  programs and coding agents. `zig build api` writes them from the source; `zig build api-check`
  compares them with the source and the compiler.
- [Motion evaluations](../evals/motion/README.md): three small tasks, with checks that run, for someone
  new to `zui.motion`.
- [Compositors](compositors.md): how KWin, Hyprland and Mutter differ, and what zui does about it.
- [Changelog](../CHANGELOG.md): what changed in each version, with migration notes.
- [Contributing](../CONTRIBUTING.md): the check script, the rules, snippet markers, commit identity.
- [Measuring](measuring.md): how a number about zui is taken, so that two of them can be compared.
- [What zui can do](features.md): everything in 0.5.0, gone through before every release so that nothing gets lost.
- [What is missing](missing.md): what zui doesn't do yet.
- [The logo](brand/README.md): its files, its colours, and where each belongs.

## Plans and old pages

- [The GPU plan](gpu-plan.md): the steps to windows painted on the card, each with its gate; 1 to 5 are done.
- [Archive](archive/README.md): the first plan and the studies from December 2026. They say why things are as they are, not what zui is today.
