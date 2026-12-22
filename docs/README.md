# zui documentation

zui is a small Wayland UI library for Zig 0.17.1, for Linux 6.0 or newer (KDE Plasma first),
with Android next. It is being built in phases (see [PLAN.md](../PLAN.md) §6); what comes next is
in [NEXT_PLAN.md](../NEXT_PLAN.md). This page lists every document.

## Start here

- [Getting started](getting-started.md): what works today, what is coming, and how to add zui to an
  app.
- [Architecture](architecture.md): the layers, the module map, how the build keeps the layers
  apart, and the rules every change follows.
- [Motion](concepts/motion.md): animate something, replay any instant of it, and find out why it is
  wrong. The [motion and agent tooling plan](motion-plan.md) covers the primitives, replay tools,
  performance targets and acceptance tests for animation; the guide ends with the results.
- [Porting an app onto zui](porting.md): moving an app with its own Wayland, D-Bus and font code
  onto zui, in the order that worked for lull, and what caught us.
- [Working at scale](working-at-scale.md): a proposal (2026-12-11) for keeping zui workable across
  Linux, Android, Windows and iOS: one core and a backend per platform, a code map, testing four
  platforms from one PC, one platform at a time. It says which parts exist.

## Concepts

How zui thinks. One page per idea.

| Page | About |
|---|---|
| [Memory](concepts/memory.md) | Who allocates, the "no hidden allocations" rule, fixed buffers, the environment |
| [Protocols](concepts/protocols.md) | The Wayland wire client, interface descriptors, adding an app's own protocols |
| [Pixels](concepts/pixels.md) | Logical and device pixels, fractional scale, snapping edges |
| [Drawing](concepts/drawing.md) | The CPU canvas, colours, premultiplied alpha, damage |
| [Text](concepts/text.md) | TrueType, variable fonts, the desktop's own fonts, the rasteriser, glyph cache, what the default text tier can't do |
| [Surfaces](concepts/surfaces.md) | The display and its outputs, windows, buffers and buffer age, scale, frame pacing, blur, a window without a title bar, layer surfaces and the catcher, the session lock, the scripted compositor |
| [The loop](concepts/loop.md) | `Loop` or your own `poll`, buffered messages first, bounded reads, deadlines, workers |
| [Input](concepts/input.md) | The seat, pointer frames and drags, scrolling, keys by position or by layout (xkb), key repeat on the loop, cursor shapes, the clipboard |
| [D-Bus](concepts/dbus.md) | The session bus without libdbus, serving an object, the portal's theme, a tray icon with a menu |
| [Widgets](concepts/ui.md) | `Ui` and `zui.run`: the counter app, a frame, ids, keys and scopes, the button, the theme, testing a view without a window |
| [Controls](concepts/controls.md) | Toggles and segmented choices, keyboard navigation, disabled states, sizing and testing |
| [Motion](concepts/motion.md) | Springs that turn round, flings, sequences, transforms, the event's time, reduced motion, replaying one instant, debugging, what it costs |
| [Layout](concepts/layout.md) | Placed at once or flexible: regions, sizes and floors, alignment and baselines, clips and input, drawing your own thing in a box, what it costs |

Planned (PLAN.md §5.1): their own pages for focus and theming, as the phase 3a widgets grow.

## Decisions

One short page per big decision: the context, what was decided, and what follows from it.

| # | Decision |
|---|---|
| [0001](decisions/0001-immediate-mode.md) | The widget layer is immediate mode |
| [0002](decisions/0002-own-wire-client.md) | zui speaks the Wayland wire protocol itself, without libwayland |
| [0003](decisions/0003-licence-mit.md) | zui is MIT-licensed |
| [0004](decisions/0004-interface-descriptors.md) | Each protocol interface is a constant descriptor, so an app's own protocols share zui's connection |
| [0005](decisions/0005-widget-ids.md) | Widget ids are 64-bit hashes of the label in a scope, with a `.key` for changing labels |

## Reference

- **API reference:** `zig build docs` writes it to `zig-out/docs` from the doc comments. Open
  `zig-out/docs/index.html` through a local web server (for example `python3 -m http.server -d
  zig-out/docs`); browsers won't load its WebAssembly from a `file://` page.
- **The API as data:** [motion](api/motion.json), [ui](api/ui.json) and [run](api/run.json) list every public
  name of those layers with its signature, fields, doc comment, source line and tested examples, for
  programs and coding agents. `zig build api` writes them from the source; `zig build api-check`
  compares them with the source and the compiler.
- [Motion evaluations](../evals/motion/README.md): three small tasks, with checks that run, for someone
  new to `zui.motion`.
- [Compositors](compositors.md): how KWin, Hyprland and Mutter differ, and what zui does about it.
- [Changelog](../CHANGELOG.md): what changed in each version, with migration notes.
- [Contributing](../CONTRIBUTING.md): the check script, the rules, snippet markers, commit identity.
- [Cleanup, 2026-12-13](cleanup-2026-12-13.md): what the cleanup after `c4a9aae` removed or merged,
  why, and how to bring any of it back.

## Background

- [Plan, 2026-12-09](../PLAN.md): goals, rules, design, phases, testing and risks.
- [Research, 2026-12-08](research-2026-12-08.md): where the code comes from, and the survey of
  other toolkits.
- [Research, 2026-12-09: the widget core](research-2026-12-09-widget-core.md): how Clay, Dear ImGui,
  egui, dvui, GTK4, Slint, Flutter and others do layout, input, damage, frame memory, focus,
  animation, scrolling, test harnesses and theme tokens, with zui's phase 3a choices.
- [Rune, 2026-12-10](research-2026-12-10-rune-lessons.md) covers GPU rendering and profiling.
  Its platform and milestone proposals predate the [current plan](../NEXT_PLAN.md).
- [Rune follow-up, 2026-12-19](research-2026-12-19-rune-interaction.md) covers scroll anchoring,
  cancelled presses, motion audits, frame delivery, pointer handling and password fields.
- [Research, 2026-12-19: runara](research-2026-12-19-runara-lessons.md): what zui can take from
  runara's damage history, editor text layout, text caches and GPU batching, and what to avoid.
- [Five UI libraries, 2026-12-19](research-2026-12-19-ui-libraries.md) gives one experiment each
  from Kirigami, Masonry, Gio, Parley and LVGL for the current Linux and Android plan.
- [Gio deep dive, 2026-12-19](research-2026-12-19-gio.md) traces list layout, nested scrolling,
  focus, touch and caret deadlines, with a 10,000-row headless probe.
- [LVGL deep dive, 2026-12-19](research-2026-12-19-lvgl.md) tests damage merging, opaque coverage,
  partial flushes and idle refresh, and examines buffer and thumbnail lifetimes.
- [Chromium and Skia, 2026-12-19](research-2026-12-19-chromium-skia.md) checks Skia's blend
  rounding and kernels against zui's, cc damage, occlusion and buffer catch-up, scroll latching and
  views text editing, with a rounding, speed and copy-forward probe.
- [Helium's independent Chromium and Skia study, 2026-12-19](research-2026-12-19-chromium-skia-helium.md)
  covers mask rounding, baseline CPU builds, glyph eviction, Wayland feedback and text editing.
  Section 2.1 explains how the two studies counted rounding differences.
