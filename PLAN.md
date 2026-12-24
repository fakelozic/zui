# zui: the plan

The [motion and agent tooling plan](docs/motion-plan.md) expands the animation work in
phase 3a. It covers the independent maths layer, its use in a view and how to verify both.

Written 2026-12-09, revised the same day after a review (each point was checked against the code; see §12).
Zig 0.17.1. **Status: approved 2026-12-09, with the §11 recommendations.** Wave 1 is in progress: phase 0, phase 1
and the `draw` and `text` half of phase 2, built by three agents in parallel.
**Update 2026-12-12:** phases 0 to 2 are done, and phase 3a has begun: the `Ui` core, the button, `zui.run` and the
headless harness, compiled and tested as `examples/counter` (§4.2; [Widgets](docs/concepts/ui.md)). The motion
plan is built too: `zui.motion`, its use in a view, replay, the API index and the evaluations, with results and what is
still unmeasured in [Motion](docs/concepts/motion.md#results).

This plan builds on the [research](docs/research-2026-12-08.md). The research is still right about *what* to build
from (our own code, not someone else's toolkit). This plan changes *how far* to go: the goal is now that **every
future app starts on zui and is easy to write**, and zui ships with **proper documentation**.

### Quality checklist for phase 3a

The current desktop target is KDE Plasma on Wayland. Mutter provides a second, isolated
display for measuring frame pacing. Keep physical display results separate from CPU timings.

- [x] Build the counter in a new Zig project with the [published dependency](docs/getting-started.md#adding-zui-to-an-app).
  Build it again from the local package on every `scripts/check.sh` run.
- [x] Make a drag reach the release point even when it arrives between frames. Replay one
  million pointer events with varied timing, missed frames, releases and cancellations.
- [x] Compare [CPU fills and redraws](docs/concepts/drawing.md#frame-times) with the previous
  renderer on the same core. Check fractional scale, clipped shadows, padded rows and both
  buffer formats.
- [x] Run the full suite in Debug, ReleaseSafe and ThreadSanitizer. Run the drawing tests
  on baseline x86-64, then the drawing, text and UI tests under ARM64 emulation.
- [x] Inspect the compiled solid fills for SSE2, AVX2, ARM NEON and AVX-512. Keep one
  portable Zig implementation and let the build target select its width.
- [x] Exercise the motion window on private KWin and Mutter displays. Verify it sleeps while
  waiting for KWin and at rest on Mutter.
- [ ] Measure visible presentation and input latency at 144 Hz on KDE. Virtual KWin in the
  software sandbox does not supply the callbacks needed to measure pacing.
- [ ] Measure AVX-512 on a compatible CPU before choosing any processor-specific fast path.
- [ ] Review the remaining phase 3a work and publish a versioned package with the new APIs
  once the interface is ready. The current widget API is still a preview.

---

## 1. What changed since the research

1. **The goal grew.** The research aimed to remove copies between lull and tape and left widgets for "later". The new
   goal is a library a new app can start from on day one. So the widget layer and the app runner move from "later"
   to the centre of the plan, and documentation becomes a deliverable, not an afterthought.
2. **A third app exists: ryos** (started 2026-12-08: panel, launcher, notifications, lock screen, Settings). It copied
   lull's code:

   | File | lull vs ryos (diff lines) |
   |---|---|
   | `sys.zig`, `tools/scanner.zig`, `dbus/wire.zig` | **0** (identical) |
   | `font.zig` | 4 |
   | `wayland/wire.zig` | 43 (ryos adds `adopt` for objects the server creates) |
   | `dbus/conn.zig` | 57 |

   So the research's "rule of two" is already met for the whole software-drawn (CPU) tier and for D-Bus.
3. **Three apps, three widget layers, all hand-rolled:**
   - tape `gui/ui.zig`: immediate mode. Hit rects by id hash, hover and press fades, tooltips, `wake_at`, smooth
     scroll.
   - ryos `settings_app.zig`: a list of `{box, kind}` items rebuilt on each layout, then painted and hit-tested.
   - lull `window/ui.zig`: coordinates written by hand.

   They also have three colour types (lull `Colour` with no alpha, ryos and tape `Color` with alpha) and three
   rectangle types.
4. **Every app rewrites the window plumbing:** binding globals, configure, scale, buffers, seat, pointer, cursor
   shape, scroll and drag. In ryos's Settings app, the `App` struct and `run` are about 480 lines, and some of that is
   real app logic (estimate).
5. **The copies keep drifting:**
   - ryos's Settings window has no fractional scale (whole-number `preferred_buffer_scale` only). lull, tape and the
     ryos panel have it.
   - ryos links xkbcommon, libpng, libjpeg, librsvg and cairo at build time, which breaks the "no `-devel` packages"
     rule.
   - ryos's `draw.zig` makes the corner exponent a runtime `pub var` (Settings can switch G2/G1/square), while tape
     pins it as a comptime constant shared with GLSL.
6. **The next apps are known:** ryos's own plan asks for a "minimal widget kit: text entry, xkbcommon compose,
   client-side key repeat, focus, scrolling, paste" (its Phase 1), and for a file manager, **buzz**, in the same look.
   These are zui's first customers.

---

## 2. Goals and non-goals

### Goals (each one is checked by a test or a measurement)

| Goal | How we check it |
|---|---|
| **Easy:** a themed window with a few working controls takes about 40 lines of app code; a settings page takes about 150 | `examples/counter` and `examples/settings` stay that short |
| **Small:** a hello window costs ≤ 3 MB RSS at scale 1 (tomat-glass measured 2.0–2.2 MB) | measured in the sandbox, ReleaseSafe, kept as a budget test |
| **Idle is free:** no wake-ups while nothing changes | the loop sleeps in `poll` with no timeout; checked from `/proc/<pid>/stat` over 20 s |
| **Redraw only what changed, automatically** (ryos measured 1% CPU for a full repaint every second, ~0.05% when only the clock is redrawn) | a damage test: changing one label damages only that label's rect |
| **No hidden allocations:** steady frames allocate nothing | a counting allocator asserts 0 allocations on frames 10–20 of every example |
| **Native Wayland on three compositors:** KWin 6 (lull, tape), Hyprland 0.57 (ryos), Mutter (fallback with client-side decorations) | sandbox runs on all three |
| **No build-time C dependencies:** libwayland, EGL, xkbcommon, HarfBuzz, image libraries are `dlopen`ed only when used | a clean container with no `-devel` packages builds zui and the examples |
| **Documented:** every public name has a doc comment, and every code sample in the docs compiles | `scripts/check.sh` fails otherwise (§5) |

### Not now

- X11 and macOS. (Android and Windows moved into scope on 2026-12-09: see §13.) still (the Android camera)
  keeps its own GPU code.
- IME (`text-input-v3`) and multi-line rich text editing. Single-line text fields are in scope (§6, phase 4).
- Accessibility. It stays a spike, but the element tree is designed so a screen-reader bridge can be added later
  (§4.4).
- Declarative markup, a retained widget tree, Lua. ryos's Lua stays in ryos.
- Complex scripts (Arabic, Indic), emoji and font fallback in the default text tier. These need the optional
  HarfBuzz tier (phase 7). The docs will say this plainly.

---

## 3. Rules (updated)

- **Real screens first.** A widget or feature goes into zui when a real screen needs it: one in lull, tape or ryos,
  or a planned one (buzz, the ryos launcher). This replaces the old "rule of two", which made sense for moving code
  but would block building widgets.
- **Move code first, then improve it.** When a piece exists in an app, start from the best copy and keep every fix
  from the others.
- **No hidden allocations.** The caller passes the allocator. Frame memory reaches a high-water mark and is reused.
  Large scratch memory lives in statics, so pages that are never touched cost nothing.
- **Two ways to run:** `zui.run` owns the `poll` loop for simple apps. Every lower layer still exposes its file
  descriptors and deadlines, and never blocks, so an app like lull's window process can keep its own loop.
- **Always dispatch buffered events before an update** (lesson 2026-12-08: a missed first `configure`).
- **Logical pixels in, device pixels out.** Text baselines, box edges and 1 px borders snap to whole device pixels,
  so they stay sharp at 1.25× and 1.5×.
- **Docs ship with the code.** A phase isn't done until its docs and examples are (§5).
- Zig **0.17.1**. Upgrade zui first, then each app on its own schedule.

---

## 4. Design

### 4.1 Layers

```
 app code
 ──────────────────────────────────────────────────────────────────────────────────────
 zui.run        the easy path: one call opens windows, runs the loop, calls your view    (optional)
 zui.ui         ids and state, layout, widgets, focus, theme, animation
 zui.draw       Color, Rect, a list of draw commands; CPU canvas (default), GPU painter (later)
 zui.text       TrueType, rasteriser, glyph cache, measure, wrap, ellipsis   [HarfBuzz tier later]
 zui.surface    toplevel, layer (overlay + catcher), lock, popup, blur, shm buffers, scale, frames
 zui.input      seat, pointer, keyboard (positional or xkb), key repeat, clipboard, cursor shapes
 zui.wl         own wire client, one scanner, protocol XMLs, a build helper
 zui.desktop    theme sources (kdeglobals, portal), icon themes, .desktop files, images
 zui.dbus       wire, connection; tray item and host, menus, MPRIS, notifications client and server
 zui.os         sys, signals, spawn, private_file, sync, why, dlopen loader, log, queue, split
```

Each layer works without the ones above it. lull's window process can use `surface` + `draw` + `ui` and keep its
own loop; a command-line tool can use only `os`.

### 4.2 What a new app looks like

Settled in phase 3a. `main` and the first three lines of `view` are compiled now, as `examples/counter`
(2026-12-12; its label reads `"Count: {d}"`); `toggle` and `slider` are still illustrative.

```zig
const std = @import("std");
const zui = @import("zui");

const State = struct { count: u32 = 0, blur: bool = true, volume: f32 = 0.5 };

pub fn main(init: std.process.Init) !void {
    var state: State = .{};
    try zui.run(init, State, &state, .{
        .app_id = "io.github.fakelozic.counter",
        .title = "Counter",
        .size = .{ 320, 220 },
        .view = view,
    });
}

fn view(ui: *zui.Ui, s: *State) void {
    ui.column(.{ .pad = 16, .gap = 10 });
    defer ui.end();

    ui.heading("Counter");
    ui.label("{d} clicks", .{s.count});
    if (ui.button("Add one", .{ .kind = .primary })) s.count += 1;
    _ = ui.toggle("Blur behind", &s.blur);
    _ = ui.slider("Volume", &s.volume, .{});
}
```

`zui.run` takes `std.process.Init`, because it needs an allocator and the environment anyway. lull, tape and ryos
use `Init.Minimal` today, so this was measured (probe, 2026-12-09) with an empty program linked to libc:

| `main` takes | ReleaseSafe RSS | Debug RSS |
|---|---|---|
| `std.process.Init.Minimal` | 2.07 MB | 3.20 MB |
| `std.process.Init` | 2.21 MB | 6.62 MB |

So `Init` costs about 0.14 MB in the build the budget is measured in. The 3 MB goal still holds. The low-level path
below takes the raw environment, so it works from `Init.Minimal` too.

The low-level path, for an app that owns its loop:

```zig
var conn = try zui.wl.Conn.open(init.environ);                         // works from Init.Minimal
var win = try zui.surface.Toplevel.create(&conn, .{ .app_id = "...", .size = .{ 360, 480 } });
var ui: zui.Ui = try .init(gpa, .{ .theme = &theme, .fonts = &fonts });
// In the app's own poll loop:
while (try conn.next()) |m| if (win.handle(m)) |ev| ui.input(ev);   // buffered events first
if (win.wantsFrame()) {
    ui.begin(win.frameInfo());
    view(&ui, &state);
    try win.present(&conn, ui.end());                                  // only damaged rects
}
```

### 4.3 Widget identity and state

- **Immediate mode:** the app describes the screen from its own state every frame. zui keeps only small per-widget
  state (hover, press, focus, fade, scroll offset, text cursor), keyed by an id.
- **Only widgets with state get ids:** buttons, toggles, sliders, fields, scroll areas, anything with a fade.
  Text that only shows something (two "None" cells, two "—" dashes) has no id and can repeat freely. The damage
  fingerprint (§4.5) knows it by its place in its parent.
- **Ids** are a hash of the parent's id plus the label, or an explicit key: `ui.scope(row.id)` in loops,
  `.{ .key = ... }` when two widgets share a label **or when a label changes** (a "Play" button that becomes "Pause"
  would otherwise lose its hover and press state). This is Dear ImGui's model; tape already keys by "a hash of what
  the thing is". Debug builds and tests fail on a duplicate id within one frame.
  - The alternative is `@src()` (dvui). It adds `@src()` to every call and still needs `.id_extra` in loops.
    **Decided 2026-12-09:** hashed labels plus scopes, with 64-bit ids (32-bit ids clash with 1.2% odds at 10,000
    live ids); see `docs/decisions/0005-widget-ids.md`.
- State for ids not seen for a few frames is dropped.

### 4.4 Layout

- Each frame builds a tree of elements in a frame arena, then lays it out in two passes: size (fixed, fit content,
  grow, min/max) and place (padding, gap, alignment). This is Clay's model, written in Zig.
- Containers: `row`, `column`, `stack` (overlap), `grid`, `scroll`. Helpers on top: `section`, `settingRow` (title,
  note and a control on the right, as in ryos Settings), `toolbar`, `sidebar`.
- Input is matched against the **previous** frame's rects by id. This is the standard immediate-mode trade-off
  (ImGui, dvui, Clay). If hover changes because the layout moved, zui runs one more frame.
- Every element carries a **role** (button, slider, text…) and a label. That costs almost nothing now and is what
  an AT-SPI bridge would need later.

### 4.5 Drawing: one command list, damage, two tiers

- `zui.ui` doesn't draw pixels. It emits a **draw list**: boxes (rect, radius, corner exponent, fill, border,
  shadow), gradients, text runs, images, icon paths, clip push and pop, and the blur-region shape.
- **Damage is automatic.** Each element gets a fingerprint (its rect, style and content). Elements whose fingerprint
  changed give dirty rects. Only commands that touch a dirty rect are replayed, clipped to it, and only those rects
  are sent with `damage_buffer`. With two shm buffers, a buffer's damage is everything that changed since it was last
  shown (buffer age). This generalises ryos's clock trick and lull's damage rects. Three rules, tested from day one:
  - A changed, moved or removed element damages its **old and new** rects, or its old pixels stay on screen.
    Two unchanged elements that swap paint order damage their overlap (added after the v0.0.1 review, ZUI-02).
  - Damage uses the **paint bounds**, not the layout rect: shadows and borders spill outside it.
  - Each dirty rect is **cleared before replay**: to the window background on opaque XRGB, and to transparent (a
    "source" write, not a blend) on premultiplied ARGB glass. Otherwise anti-aliased edges and alpha build up.

  A resize, a scale change or a theme change damages the whole surface.
- **CPU canvas (default):** lull's `canvas.zig` (clip and damage rects, paths, strokes, images, cached glyphs) merged
  with ryos's `draw.zig` (squircle coverage with a runtime exponent, circles, the frost gradient). New: box shadows
  (an analytic blurred-box formula, no blur pass) and premultiplied ARGB for see-through glass. lull's window uses
  opaque XRGB, the glass and ryos use ARGB, so both stay supported.
- **GPU painter (phase 7):** tape's SDF instanced-quad painter consumes the same draw list. The list is plain data, so
  this is not "one renderer behind a vtable", which the research warned against.
- The squircle: one default exponent (5, "G2"), a comptime check that ties it to the GLSL copy, and a per-box
  override for apps that let the user choose (ryos).

### 4.6 Text

- lull's `font.zig` is the base: `glyf`, `cmap` 4/12, advances, GPOS pair kerning, and the font-rs signed-area
  rasteriser. ryos's copy differs by 4 lines.
- Glyph cache, measure, wrap, ellipsis cut on UTF-8 boundaries (ryos `ui.fit` and `ui.wrap`), tabular digits,
  weights as separate faces.
- Fonts come from the app (`@embedFile`) or from the system by name (lull maps the system's Inter so its pages are
  shared). An optional `zui-fonts` module embeds Inter (SIL OFL 1.1) for apps that want zero setup.
- A fuzz target for the TrueType parser, since system fonts are outside input.

### 4.7 Input

- **Pointer:** enter, leave, motion, buttons, scroll (including high-resolution `axis_value120`), grouped by
  `wl_pointer.frame`. Drags capture the pointer until release.
- **Keyboard:** positional key codes with no library (lull's way, enough for shortcuts), or xkbcommon through
  `dlopen` for real text, compose and layouts (tape's way; ryos links it today). Key repeat from `repeat_info`.
- **Focus:** Tab and Shift+Tab in build order, Enter or Space activates, arrows move sliders, segments and lists,
  Esc closes menus and dialogs.
- **Clipboard:** `wl_data_device` paste (tape has it) and copy (new: zui serves the data on a pipe).

### 4.8 Surfaces

| Surface | From | Notes |
|---|---|---|
| Toplevel | lull `window/main.zig`, tape `window.zig`, ryos `settings_app.zig` | xdg-shell, server-side decorations on KWin; tape's client-side frame (shadow, squircle corners, resize edges) as the fallback for Mutter; min and max size (`set_min_size`, `set_max_size`); activation tokens; fractional scale + viewport; cursor shapes |
| Layer | lull `timer/glass.zig`, ryos `shell.zig` | layer-shell: anchors, margins, exclusive zone, keyboard mode; lull's invisible "catcher" for input; one per output |
| Lock | ryos `lock.zig` | `ext-session-lock` |
| Popup | new | `xdg_popup` for menus, dropdowns and tooltips that leave the window. No app uses it yet; tape draws its menus inside the window. `xdg_positioner` flip and slide rules so a menu stays on screen, and the grab uses the serial of the click that opened it. Compositors differ most here, so each case goes into `docs/compositors.md` |
| Blur | all three | `ext-background-effect` region from the ui's glass shapes. KWin reads the region relative to the window geometry, not the surface, so leave out the shadow margin (lesson 2026-12-06) |

Also: shm buffer pools with release tracking, resize, frame callbacks for animation, and lull's "unseen" rule
(stop drawing when the compositor stops sending frame callbacks). One app can have many surfaces (the ryos shell has
a panel per output, a launcher and notification cards).

### 4.9 Theme

- `zui.Theme` is a struct of tokens: colours (base, surface, glass and its alpha, text, dim, faint, accent, warn,
  danger, line, highlight), metrics (radius, corner exponent, spacing) and text styles.
- Built-in dark and light themes. Sources: KDE `kdeglobals` with inotify (lull), and the freedesktop portal's
  `color-scheme` and `accent-color` (through `zui.dbus`). ryos's 12 themes stay in ryos as data that fills the struct.
- A theme change damages the whole window.

### 4.10 Loop, timers, threads

- `zui.Loop` polls the Wayland fd, the app's own fds and the next deadline. Animations ask for a frame callback, and
  `ui.wakeAt(t)` schedules a frame later (tape's tooltips). Nothing changing means `poll` with no timeout.
- The UI runs on one thread. Workers post to a `zui.os.Queue` that wakes the loop through an eventfd (tape's pattern).
- `zui.os.split`: lull's host and window-child pattern as an option, so closing a window gives all its memory back.

### 4.11 Protocols: zui's set and an app's own

Today `wayland/wire.zig` imports one generated `protocol` module and stores a closed `p.Interface` enum for each
object. It also uses that enum to know which events carry file descriptors (`fdsIn`). That works while one app owns
both. Once `Conn` lives in zui, an app with its own protocols must still share the connection. The 14 XMLs split
cleanly:

- **zui ships 11:** `wayland`, `xdg-shell`, `xdg-decoration`, `xdg-activation`, `xdg-output`, `wlr-layer-shell`,
  `ext-session-lock`, `viewporter`, `fractional-scale`, `cursor-shape`, `ext-background-effect`.
- **ryos keeps 3** that only a shell needs: `wlr-foreign-toplevel-management`, `wlr-virtual-pointer`,
  `virtual-keyboard`.

The plan: the scanner emits one constant **descriptor** per interface (name, version, which messages carry fds),
like libwayland's `wl_interface`, and `Conn` stores a pointer to it instead of an enum. `zui.protocols(b, …)`
generates an app's extra XMLs as a separate module whose objects use the same `Conn`. The alternative is for zui's
build to take the app's XMLs and generate one combined module. That keeps `switch` on an enum, but zui's own module
then differs per app. Settle it in phase 1 with ryos's 3 extra protocols as the test.

### 4.12 Where the code comes from

| zui module | Best source today | Lines (`wc -l`) |
|---|---|---|
| `os` | lull `sys`, `signals`, `spawn`, `private_file`, `sync`, `why`, `ffi/load`, `log/*` + tape's additions (stdout pipe, `unload`, private_file hardening) | ~1,600 |
| `wl` | lull `wayland/wire.zig` (roundtrip fixes) + ryos's `adopt`; `tools/scanner.zig`; 11 general protocol XMLs (§4.11) | ~800 |
| `draw` | lull `window/canvas.zig` 473, ryos `draw.zig` 246 + `shm.zig` 52, tape `png.zig` 95, tape `icons.zig` 444 (icon paths) | ~1,300 |
| `text` | lull `font.zig` 683 + `window/fonts.zig` 76, ryos `ui.zig` fit and wrap | ~900 |
| `surface`, `input` | lull `window/main.zig` (generic part, est. ~450 of 860), lull glass (est. ~300 of 707), ryos `lock.zig` 505, ryos `kbd.zig` 215, tape clipboard and CSD from `window.zig` 1,163 | ~2,000 (est.) |
| `ui` | tape `ui.zig` (ids, fades, tooltips, scroll), ryos `settings_app.zig` (rows, segments, sliders, grids) | mostly new, ~2,500 (est.) |
| `desktop` | lull `timer/theme.zig` 193, ryos `icon_theme.zig` 702, `appicon.zig` 499, `apps.zig` 301, `image.zig` 144 | ~1,800 |
| `dbus` | `dbus/wire.zig` 643 (identical), `conn.zig` 345/292, lull `remote/bus.zig` (generic half of 1,440), ryos `notify.zig` 678 | ~2,000 (est.) |
| `gpu` (phase 7) | tape `egl` 182, `gl` 124, `gfx` 697, `atlas` 176, `fonts` 786, `wl` 74, `tools/wlgen` 393 | ~2,400 |

---

## 5. Documentation

You asked for proper documentation, so it's planned like code: a structure, rules that keep it true, and checks
that fail when it drifts.

### 5.1 What gets written

| Kind | For | Where |
|---|---|---|
| **Getting started** | someone starting a new app | `docs/getting-started.md`: add zui with `zig fetch`, the first window, run it, test it headless |
| **Concepts** | understanding how zui thinks | `docs/concepts/`: the loop and frames; logical and device pixels; ids and state; layout; drawing and damage; text (and what it can't do); input and focus; surfaces; theming; memory rules; testing |
| **Widget catalogue** | picking a widget | `docs/widgets/`, one page each: a picture of every state in dark and light, the API, keyboard behaviour, which app uses it |
| **Cookbook** | getting a common screen done | `docs/cookbook/`: settings page, list with thumbnails, search field, context menu, confirm dialog with a countdown, floating overlay pill, tray icon with a menu, background worker, animation |
| **API reference** | exact signatures | Zig's own generated docs: `zig build docs` → `zig-out/docs` (`Compile.getEmittedDocs`, checked in the 0.17.1 std source) |
| **Compositor notes** | "why does this look different on Hyprland?" | `docs/compositors.md`: KWin, Hyprland and Mutter differences, drawn from the lessons log |
| **Porting guide** | moving lull, tape, ryos (and older code) onto zui | `docs/porting.md` |
| **Architecture and decisions** | maintainers, future sessions | `docs/architecture.md` (layers, module map, rules) and `docs/decisions/NNNN-*.md` (one short page per big decision: immediate mode, own wire client, licence…) |
| **Changelog** | upgrading an app | `CHANGELOG.md`, with migration notes for every breaking change |
| **Contributor guide** | people and agents working on zui | `CONTRIBUTING.md`: the check script, the rules, the Zig knowledge bank, commit identity |

Plus `examples/`: `hello`, `counter`, `settings`, `list`, `overlay`, `tray`, `lock` (nested sandbox only) and a
`gallery` app with every widget, used for docs pictures and for trying the look by hand.

### 5.2 Rules that keep the docs true

- **Every public name has a doc comment** (`///`), and every file a `//!` header. `tools/doccheck.zig` walks the
  syntax tree with `std.zig.Ast` (present in 0.17.1) and fails the check on a missing one.
- **No uncompiled code in the docs.** Each code block in `docs/` is copied from a region of an `examples/` file that
  the build compiles. `tools/docsnip.zig` refreshes the copies, and the check fails if a copy is stale.
- **Pictures come from tests.** The widget pictures are the golden PNGs that the tests already compare against, so a
  picture in the docs can't show an old look.
- **Docs are part of "done".** Each phase lists the pages it must add (§6).
- **Style:** plain English, short sentences, British spelling as in the README. Say what was measured and what is an
  estimate.

Publishing the generated API docs to GitHub Pages is possible later. It's outward-facing, so I'll ask first.

---

## 6. Phases

Each phase ends with: zui's check passes; every app that was moved passes its own tests (unit, `scripts/check.sh`,
window e2e, sandbox runs) **with the test count checked, not just the exit code**; each app's memory figure is
within noise of before; and the phase's docs are written.

| # | Phase | What | Apps moved | Docs added |
|---|---|---|---|---|
| 0 | **Set-up** | Licence; `build.zig` / `build.zig.zon` (min 0.17.1); `scripts/check.sh` (fmt, tests, ReleaseSafe build, doc check, snippet check, test count); docs skeleton; `CONTRIBUTING.md`. A probe: `zig fetch` of this SHA-256 GitHub repo (Zig's git fetcher has SHA-256 code, but we haven't run it against GitHub). | – | getting-started stub, architecture, decisions 0001–0003 |
| 1 | **Foundation: `os` + `wl`** | Merge the OS layers of lull and tape, keeping every fix; wire client (lull's roundtrip fixes + ryos's `adopt`) with interface descriptors (§4.11); one scanner and a build helper `zui.protocols(b, …)`; the 11 general XMLs; wire round-trip tests; a fuzz target for the decoder; the start of an in-process fake compositor | lull (OS + wire); tape (OS, which has everything but `ffi/load`); ryos (`sys` + wire, plus its 3 own XMLs through `zui.protocols`; it has no other OS files) | concepts/loop, memory |
| 2 | **Pixels: `draw`, `text`, `surface`, `input`, `Loop`** | Shared `Color` and `Rect`; the merged CPU canvas with shadows and premultiplied alpha; text; toplevel, layer and lock surfaces; blur; shm buffers; fractional scale; seat, pointer, positional keys, xkb via `dlopen`, repeat, cursor shapes; frame pacing; canvas goldens; `examples/hello` within its budget | ryos Settings window plumbing; lull window and glass | concepts/pixels, drawing, text, input, surfaces; compositors |
| 3a | **The widget core: `ui` + `zui.run`** — *the "easy apps" milestone* | Element tree and layout; ids and state; theme; damage fingerprints with the three rules (§4.5); focus and keyboard; animation (tape's fades); the 3a widgets from §6.1; `zui.run`; the headless test harness; the zero-allocation and damage tests; `examples/counter` | – | concepts/ids-and-state, layout, theming, testing |
| 3b | **The settings kit, and the proof** | The 3b widgets from §6.1; goldens for every widget; `examples/settings` and `gallery` | **ryos Settings rebuilt on `zui.ui`**, pixel-compared with its current look (it was matched to a CSS prototype, so any drift shows) | widget catalogue; cookbook: settings page |
| 4 | **Text entry and popups** | Single-line text field (caret, selection, mouse select, copy and paste, undo, password mode); xkb compose; clipboard copy; `xdg_popup` menus, dropdowns, tooltips; dialogs | ryos launcher search and lock password; then **buzz starts on zui** | widgets; cookbook: search field, context menu, dialog |
| 5 | **Desktop and D-Bus** | D-Bus wire and connection (merge lull and ryos); tray item (lull) and host (ryos plan); dbusmenu; MPRIS; notifications client (lull) and server (ryos); portal colour scheme and accent; KDE theme; icon themes and `.desktop` files (ryos); PNG decoding in Zig; JPEG and SVG through `dlopen` (§8) | lull tray and remote; ryos notifications and icons | cookbook: tray icon, notifications; concepts/theming update |
| 6 | **Process split** | lull's host and window-child pattern as `zui.os.split`: spawn, non-blocking queue, line framing (the app defines its messages) | lull | cookbook: tray app whose window frees its memory |
| 7 | **GPU tier** | Scanner's libwayland emitter (tape's `wlgen` folded in); EGL and GLES; the SDF painter reading the same draw list; atlas; HarfBuzz and fontconfig text tier | tape, including its `ui.zig` moved onto `zui.ui` | concepts/drawing (GPU), text (HarfBuzz) |
| – | **Spike: accessibility** | Feed the element tree (roles, labels, states) to AT-SPI over `zui.dbus`, the way AccessKit's Unix adapter does | – | a findings page |
| 8 | **0.1 → 1.0** | API review across all apps; a stability promise; tagged releases | all | full pass over the docs |

Phases 1–3 give the most: after phase 3b, the duplicated lower layers are gone and new apps have a widget kit. You
can stop after any phase and every app still works.

### 6.1 The first widget set (phases 3a and 3b), and who needs it

| Widget | Phase | Needed by |
|---|---|---|
| Label, heading, paragraph (wrap and "…" cut) | 3a | every app |
| Button: primary, normal, plain, icon, round | 3a | tape rows and dock; lull controls; ryos Settings |
| Toggle switch | 3a | ryos Settings ("Focus follows the mouse") |
| Segmented control | 3a | ryos Settings (corner shape, panel position) |
| Slider (drag, keys, value text) | 3a | ryos Settings (corner size, frost, glass); lull and tape volume; tape seek |
| Scroll area with a draggable bar and smooth scrolling | 3a | tape list; ryos Settings |
| Image and icon (built-in icon paths from tape, plus app images) | 3a | every app |
| Setting row (title, note, a control on the right) | 3b | ryos Settings |
| Sidebar navigation and tabs | 3b | ryos Settings pages; tape's To watch / Watched / Removed |
| Card grid with selection | 3b | ryos theme and display-mode pickers |
| List rows: thumbnail, text, actions, selection | 3b | tape list; ryos launcher; buzz |
| Progress bar, badge, key chip | 3b | tape downloads; ryos Shortcuts page |
| Tooltip, toast | 3b | tape; ryos notifications |

Text fields, menus, dropdowns and dialogs follow in phase 4.

---

## 7. Testing

- **Headless harness (new, phase 3a):** runs an app's `view` with a fake clock and scripted input ("click the button
  labelled Save", "drag the Frost slider to 80%", "type `abc`"), without a compositor. It checks widget state and
  compares the frame with a golden PNG. This is the cheapest way to test a whole screen.
- **Goldens:** every widget in every state, dark and light, at scales 1, 1.5 and 2. They are also the docs pictures.
- **Allocation test:** a counting allocator asserts that frames 10–20 of every example allocate nothing.
- **Damage test:** changing one widget damages only its rect.
- **Fake compositor:** zui's own wire code acting as a server for a few scripted interfaces (configure sequences, a
  `preferred_scale` change, late frame callbacks, events left in the buffer). It catches state-machine bugs like
  the 2026-12-08 missed `configure` without a real compositor.
- **Fuzzing:** the TrueType parser, the Wayland decoder and the D-Bus decoder: seeded rounds in every test run
  (`zui.os.fuzz`), plus `std.testing.fuzz` for long `--fuzz` runs (CONTRIBUTING.md has why both).
- **Real compositors, sandboxed:** headless Mutter, virtual KWin and nested Hyprland, generalised from lull's, tape's
  and ryos's scripts. Always `prlimit --core=1:1`, a private `XDG_RUNTIME_DIR`, and never the shared
  `/run/user/1000`. If a run can't be isolated, it's skipped and reported as not verified.
- **Downstream:** each app's own suites and memory budgets stay the final word.

---

## 8. Dependencies, images and fonts

- **Required at build time:** none beyond Zig. **At run time:** libc for `dlopen`.
- **Optional, `dlopen`ed when used:** libxkbcommon (text input), libwayland + EGL + GLES (GPU tier), HarfBuzz and
  fontconfig (complex text).
- **Images:**
  - PNG decoding in Zig (std has `flate`).
  - JPEG: libjpeg reports errors with `longjmp`, which Zig can't catch, so ryos has a small C file with a `setjmp`
    trap (lesson 2026-12-08). It also uses libjpeg's scale-on-decode (1/2 to 1/8) for wallpapers. Checked on this
    machine (2026-12-09): `libjpeg.so.62` is installed and 69 packages need it, so every desktop has it. The
    `turbojpeg` package (`libturbojpeg.so.0`, whose API returns errors as values) is in Fedora's repo but **not
    installed**. Three ways:
    1. **(recommended)** Keep the `setjmp` C file, `dlopen` `libjpeg.so.62`, and vendor the three libjpeg headers
       (`jpeglib.h`, `jconfig.h`, `jmorecfg.h`, IJG licence) from libjpeg-turbo 3.x so they match its ABI. Zig
       compiles the C file itself, so no `-devel` package is needed. (Without vendored headers the C file needs
       `libjpeg-turbo-devel`, which breaks the rule.)
    2. `dlopen` `libturbojpeg.so.0`: no C file, but users must `dnf install turbojpeg`.
    3. A JPEG decoder in Zig (baseline and progressive): no library at all, but the most work, and it needs a fuzz
       target.

    Probe option 1 in phase 5, including scale-on-decode and a broken file.
  - SVG icons through librsvg + cairo via `dlopen`, optional (a few MB of shared libraries, per the ryos lesson). The
    built-in icon set is drawn from paths and needs none of this.

---

## 9. Versioning and how apps use zui

- While a phase is moving code, apps use `.path = "../zui"`. Once it settles, each app pins a git URL plus hash and
  upgrades on its own schedule.
- Tags `v0.x.y`; `CHANGELOG.md` with migration notes. Breaking changes are fine before 1.0, but each one is listed.
- The repo uses SHA-256 object ids. Zig 0.17.1's git fetcher has SHA-256 support in its source
  (`lib/compiler/Maker/Fetch/git.zig`), but we haven't run it against GitHub yet. Phase 0 runs that probe. If it
  fails, apps stay on `.path` dependencies until it's fixed.
- ryos is changing quickly, often in other threads. Moving ryos code into zui happens on a branch, when no other
  session is editing the same files.

---

## 10. Risks

| Risk | What we do about it |
|---|---|
| The widget kit grows into a framework nobody asked for | Only widgets a real screen needs (§6.1); examples must mirror real or planned screens |
| Immediate mode plus CPU drawing costs too much | Automatic damage (§4.5), budgets as tests, ryos's measured clock case as a benchmark |
| Ported screens look slightly different | Pixel comparison of old and new renders for each port; ryos Settings is the first, strict test |
| Three compositors behave differently | Sandboxes for all three; `docs/compositors.md` records every difference |
| Docs go stale | The doc check, the snippet check and pictures generated from goldens (§5.2) |
| Zig 0.18 arrives mid-way | Pin 0.17.1; finish the current phase first; upgrade zui, then apps one at a time |
| CPU and GPU tiers drift | One draw list, shared goldens, one squircle constant with a comptime check |
| One person's time | Each phase stands alone and leaves every app working |

---

## 11. Decisions for you

| # | Question | Recommendation |
|---|---|---|
| 1 | Licence | **MIT.** You wrote all the code, so lull's and ryos's GPL and tape's missing licence don't block it. Check the font-rs attribution for the rasteriser (Apache-2.0 upstream) |
| 2 | First app to move | **ryos**: its code is the closest to lull's, its Settings app is the best test for the widget kit, and its own Phase 1 needs the kit. lull second, tape last |
| 3 | How widgets get their ids | **Hashed labels plus scopes** (Dear ImGui style), with duplicate-id checks in tests. Alternative: `@src()` at every call |
| 4 | Bundle Inter as an optional module | **Yes**, opt-in, with its OFL licence file |
| 5 | Tests in Zig only for zui itself | **Yes.** Apps keep their Python e2e suites as they are |
| 6 | CI (GitHub Actions) and publishing docs (GitHub Pages) | **Later**, after phase 3b. Both are public, so I'll ask before setting them up |

Once these are settled, phase 0 can start.

---

## 12. Review notes (2026-12-09)

A review of this plan raised the points below. Each was checked against the apps' code, the Zig 0.17.1 std source
or this machine before the plan was changed.

| Point | Checked | Result |
|---|---|---|
| `Conn` depends on a closed `protocol` enum, so app-specific protocols can't share it | `wire.zig` stores `p.Interface` per object and uses it in `fdsIn` (lull and ryos) | **Accepted:** §4.11. The review's example "lull's test fake-input" doesn't exist; ryos's 3 shell protocols are the real case |
| libturbojpeg isn't installed | `rpm -q turbojpeg`: not installed; `libjpeg.so.62` is, and 69 packages need it | **Accepted:** §8. The suggested "setjmp shim that `dlopen`s libjpeg" needs vendored headers to stay free of `-devel` packages; the plan now says so |
| Damage: moved or removed elements, shadow spill, alpha building up on ARGB | design gap in §4.5 | **Accepted:** three rules in §4.5 |
| Ids: repeated display text, and labels that change | design gap in §4.3 | **Accepted:** only stateful widgets get ids; `.key` for changing labels |
| `Init` may break the 3 MB budget | measured: +0.14 MB in ReleaseSafe, +3.4 MB in Debug | **Rejected as a risk**, kept as a note in §4.2: the budget is measured in ReleaseSafe |
| Phase 3 is too big | its row listed 13 widget families, the harness, three examples and the ryos port | **Accepted:** split into 3a (core, `zui.run`, counter) and 3b (settings kit, ryos Settings port) |
| ryos has no OS layer beyond `sys` | ryos has `sys.zig` and its own `run.zig`, none of lull's other OS files | **Accepted:** phase 1 row corrected |
| Min and max size, edge snapping at fractional scales, popup positioning | missing from §3 and §4.8 | **Accepted** |

---

## 13. Platforms (decided 2026-12-09)

*Since 2026-12-24 Android is a package of its own, [zui-roid](https://github.com/fakelozic/zui-roid), and zui is for
Linux first: see [decision 0006](docs/decisions/0006-android-in-its-own-package.md). What follows is the plan of the time.*

- **Linux 6.x is the base**, because Android phones run 6.x kernels. No code is kept for kernels before 6. (The one fallback left in `os.spawn`, marking
  descriptors close-on-exec one by one, stays: a seccomp sandbox can refuse `close_range` on any kernel.)
- **Android is the next platform.** Windows comes only once everything works and is stable. So `ui` and `zui.run`
  (phase 3a) sit on a platform layer that Wayland and Android implement (and Windows later). `draw` and `text` are already portable; `os`, `wl`, `surface`,
  `input` and `dbus` become the Linux side of that layer.
- The layer's shape comes from how well-regarded libraries split platform and UI (Slint, winit, SDL3, sokol, Flutter's
  embedder, Gio), researched in [docs/research-2026-12-09-android.md](docs/research-2026-12-09-android.md) and
  [docs/research-2026-12-10-cross-platform.md](docs/research-2026-12-10-cross-platform.md). Hardware findings from the
  standalone pure-Zig Android spike (`zui-android-demo` / Tempo, validated on Moto G52 / Adreno 610 @ 90 Hz and Nothing
  Phone (2a) / Mali-G610 MC4 @ 120 Hz / `0.87 ms` GPU) are captured in §10 of
  [docs/research-2026-12-10-cross-platform.md](docs/research-2026-12-10-cross-platform.md#L378) so zui's GPU painter,
  typography/AA pipeline, Android IME/status-bar/haptics bridge, and 120 Hz+ frame loop inherit them directly. Phase
  3a starts after that design is written down here, with a "hello on Android" milestone measured like hello on Linux
  (size, start time, RSS, frame time).

