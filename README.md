<h1>
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/brand/wordmark-dark.svg">
    <img src="docs/brand/wordmark.svg" width="178" height="68" alt="zui">
  </picture>
</h1>

A small Zig UI library for Wayland desktop apps, built from code that already ships in
[lull](https://github.com/fakelozic/lull) and [tape](https://github.com/fakelozic/tape).

**[0.2.0-dev](CHANGELOG.md)** · Latest tag [v0.1.0](https://github.com/fakelozic/zui/tree/v0.1.0) · Read `zui.version` to check which version your app uses.

**Status: phases 0–2 built** (`os`, `wl`, `draw`, `text`, `surface`, `input`, `dbus`), with docs and 876 tests.
Phase 3a includes buttons, [toggles and segmented controls](docs/concepts/controls.md).
[`zui.motion`](docs/concepts/motion.md) moves things the same way at any frame rate (`examples/motion`). See [Getting started](docs/getting-started.md), the [plan](PLAN.md) and what comes next
([NEXT_PLAN.md](NEXT_PLAN.md)).

**Platforms:** Linux 6.0 or newer on Wayland today, KDE Plasma (KWin) first. Android is next. The phase 0–2 layers have passed
tests on a 64-bit ARM phone (`scripts/android-tests.sh`). The new `ui` and `run` tests cross-compile
for Android and await a device run. Still, a camera app, uses zui's text and threads there.
The Android window and GPU layer is in design. Windows comes once everything
works and is stable ([research](docs/research-2026-12-09-android.md)). Tempo and the other apps in
[zroid-tools](https://github.com/fakelozic/zroid-tools) try out what that layer will need on real phones.

## Try it

zui is an early preview. The API will change before 1.0. The
[changelog](CHANGELOG.md) lists each break and how to migrate. You need Linux on Wayland and exactly
[Zig 0.17.1](https://ziglang.org/download/).

```sh
git clone https://github.com/fakelozic/zui && cd zui
zig build test               # 876 tests, no screen needed
zig build && ./zig-out/bin/hello   # a themed window with text
./zig-out/bin/counter        # PLAN.md's first app: a count and a button
./zig-out/bin/typography     # one variable font, any weight and optical size
./zig-out/bin/motion         # springs, a throw and a timeline
./zig-out/bin/layout         # resize a flexible settings view
./zig-out/bin/controls       # toggle settings and pick a panel position
```

The development checkout adds [flexible layout](docs/concepts/layout.md). Use `ui.flex`
to share space between controls and wrap paragraphs as the window resizes. Existing
`ui.row`, `ui.column` and `ui.place` calls continue to work outside a flexible region.

To measure [frame pacing](docs/concepts/ui.md#measuring-frame-pacing), run
`zig build bench-counter -Doptimize=ReleaseSafe`. It uses a private 144 Hz virtual display.
For CPU [drawing times](docs/concepts/drawing.md#frame-times), run
`zig build bench-canvas -Doptimize=ReleaseSafe`. This works without a display.

To add zui to an app, follow the [tested counter setup](docs/getting-started.md#adding-zui-to-an-app).
It fetches `v0.1.0`, which includes widgets, motion and `zui.run`. If you're upgrading from
`v0.0.1`, see the [migration notes](CHANGELOG.md#breaking).

Two features are opt-in in `zui.run`.

- **Typing.** Set `.text = true` to load libxkbcommon for keyboard layouts, dead keys and
  Compose. Use `Ui.textTarget` and `Ui.typed` for a field you draw yourself. By default,
  `zui.run` handles keys by position. Apps using `input.Seat` directly can enable
  [Compose](docs/concepts/input.md#typed-text-dead-keys-and-compose) with `input.Options.compose`.
- **Wayland experiments.** Use `pace_resize` to group interactive resize events within a frame,
  or `reclaim_hidden_ns` to release spare buffer memory after a window has been hidden for a while.
  Both default to off. See [Surfaces](docs/concepts/surfaces.md#interactive-resizing-experimental)
  for measurements and limitations.

## Made with zui

- [lull](https://github.com/fakelozic/lull): a small, calm player for focus sounds. Its window, the focus timer's
  floating glass, the tray and media keys all run on zui. Moving it over took about 5,000 lines out of lull, and
  sped zui up on the way: a full frame went from 66 to 17.5 ms. [Porting an app](docs/porting.md) has the steps.
- [tape](https://github.com/fakelozic/tape): YouTube videos to watch, downloaded and played in one window. Its OS
  layer, keyboard and PNG code are zui's. Its window draws with OpenGL, because libmpv plays into it, so that part
  stays its own until zui has a GPU layer.
- [still](https://github.com/fakelozic/zroid-tools/tree/main/apps/still): a fast, no-processing camera for Android.
  Its text comes from zui's font reader and rasteriser, baked per size so it stays sharp, and its threads hand work
  over with `zui.os.sync`. Its camera, GPU drawing and Android glue are its own until zui has an Android layer.
- [Tempo](https://github.com/fakelozic/zroid-tools/tree/main/apps/tempo) is a focus timer and task list for Android.
  It uses zui to read fonts and rasterise text and icons into a shared GPU atlas.

## Why

Linux comes first. Apple has SwiftUI and Android has Compose, but a Linux app today picks between GTK with
libadwaita, Qt or a web view, each large and each tied to one desktop's look. zui aims to be a small, native
toolkit for Linux apps, and then for Android and the rest.

lull and tape were written separately, and each had its own copy of the same pieces: the OS layer, a Wayland protocol
scanner, logging and process handling. The copies had already drifted, so a fix made in one app didn't reach the
other. Future apps would have added more copies.

We looked at the Zig UI toolkits that exist today (dvui, gooey, capy, mach and about 25 more). None of them fits:

- Most reach Wayland through SDL, GLFW or GTK, so they can't use **layer-shell** (floating overlays) or
  **ext-background-effect** (KWin blur).
- Their GPU paths load a GPU driver. tape measured that at about 88 MB, against 2–4 MB for our software-drawn windows.
- The closest one, gooey, has no layer-shell, no blur and no Linux accessibility, and it needs system `-devel`
  packages to build.

So zui extracts what we already have rather than adopting someone else's toolkit. The full comparison is in the
research, §3 and §4.

## Goals

- **Small:** a window should cost a few MB of RAM, and an idle app should use no CPU.
- **Native Wayland, KDE first:** our own wire client, plus layer-shell, background blur, fractional scale, cursor
  shapes and activation.
- **Good-looking:** squircle corners, soft shadows, blur and text that stays sharp at fractional scales.
- **No build-time C dependencies:** heavy libraries (libwayland, EGL, HarfBuzz, xkbcommon) are loaded with `dlopen`
  only when an app uses them.
- **Easy to test without a screen:** pixel goldens for the canvas, plus sandboxed KWin and Mutter runs.

## Shape

zui plans two drawing tiers that share types and tests, but not renderers. Only the CPU tier is built; the GPU
tier is phase 7 of the plan:

| Tier | For | How it draws | Comes from |
|---|---|---|---|
| CPU (default, built) | small apps, overlays | software canvas into `wl_shm`, damage-only redraws, own Wayland wire client | lull |
| GPU (optional, planned) | video and large lists | EGL with GLES 3, one SDF shader, glyph atlas, on libwayland | tape |

Built: `os`, `wl`, `surface` (toplevel, layer-shell, blur), `input`, `draw`, `text`, `dbus` (so far the wire, the
portal's theme, the tray and its menu), `motion`, a `ui` layer (widgets, layout, focus, theme) and `zui.run`, the
one-call way to start an app. Planned: `gpu`, HarfBuzz in `text`, `desktop` (KDE theme), the rest of `dbus` (MPRIS,
notifications) and `split` (a host process with a window child). PLAN.md §4 has the design.

## Rules and plan

[PLAN.md](PLAN.md) is the plan: goals, rules (§3), the design, documentation, phases, testing and risks. It was
approved on 2026-12-09 with the recommendations in its §11: MIT licence, ryos moves first, widget ids from labels
plus scopes, Inter as an optional bundled font, zui's own tests in Zig only, CI and GitHub Pages later.

## Docs

- [Plan, 2026-12-09](PLAN.md): what zui is, how it is built, in which order, and how it is documented and tested.
- [Next plan](NEXT_PLAN.md): what comes next, in order.
- [Cleanup, 2026-12-13](docs/cleanup-2026-12-13.md): what the cleanup after `c4a9aae` removed or merged, and how
  to bring any of it back.
- [All docs](docs/README.md): the index.
- [Research, 2026-12-08](docs/research-2026-12-08.md): an inventory of our own code and where it is duplicated, a
  survey of about 30 Zig and non-Zig UI projects, the options compared, the proposed library, the testing strategy,
  risks and sources.
