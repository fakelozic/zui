# zui

A small Zig UI library for Wayland desktop apps, built from code that already ships in
[lull](https://github.com/fakelozic/lull) and [tape](https://github.com/fakelozic/tape).

**Status: planning.** There is no code yet. This repo holds the research and the plan. The research is in
[docs/research-2026-12-08.md](docs/research-2026-12-08.md).

## Why

lull and tape were written separately, and each has its own copy of the same pieces: the OS layer, a Wayland protocol
scanner, logging and process handling. The copies have already drifted, so a fix made in one app doesn't reach the
other. Future apps would add more copies.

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

There are two drawing tiers that share types and tests, but not renderers:

| Tier | For | How it draws | Comes from |
|---|---|---|---|
| CPU (default) | small apps, overlays | software canvas into `wl_shm`, damage-only redraws, own Wayland wire client | lull |
| GPU (optional) | video and large lists | EGL with GLES 3, one SDF shader, glyph atlas, on libwayland | tape |

Planned modules: `os`, `wl`, `surface` (toplevel, layer-shell, blur), `input`, `draw`, `text` (with optional HarfBuzz),
`gpu`, `desktop` (KDE theme), `dbus` (tray, menus, MPRIS, notifications) and `split` (a host process with a window
child). Later there may be a small `ui` layer for widget state, focus and layout. The research's §5.1 has the layout
and §5.2 sketches the API.

## Rules

- **Rule of two:** code moves into zui only when two apps use it, or when a second app is about to.
- **Move code, don't redesign it.** Each step keeps every app passing its own tests and staying within its memory
  budget.
- **No hidden allocations.** The caller sizes the buffers, and large scratch memory lives in statics so untouched
  pages cost nothing.
- **The app owns the `poll` loop.** Library objects expose file descriptors and deadlines, and they never block.
- Zig **0.17.1**. Upgrade the library first, then each app on its own schedule.

## Plan

The research planned around three apps. Since then, tomat-glass has been merged into lull, so the order is now:

1. **Set-up:** this repo, a licence (MIT is the recommendation), a check script.
2. **OS layer:** `sys`, `signals`, `spawn`, `private_file`, `sync`, `why`, the `dlopen` loader and `log`. lull and
   tape both have them, which makes this the clearest duplicate. Merge the two, keeping every fix from each.
3. **One protocol scanner** with two outputs: lull's own wire client and tape's libwayland tables.
4. **CPU tier** (wire client, surfaces, layer-shell with blur, canvas, text, KDE theme), from lull. This moves when the
   next small app needs it.
5. **GPU tier** (EGL, GLES, the SDF painter, atlas, HarfBuzz text, xkb), from tape, the next time tape needs a big
   change.
6. **D-Bus** (tray, menus, MPRIS), when a second app wants a tray.
7. Later: an optional `ui` layer, and an accessibility spike (AT-SPI over our own D-Bus).

## Docs

- [Research, 2026-12-08](docs/research-2026-12-08.md): an inventory of our own code and where it is duplicated, a
  survey of about 30 Zig and non-Zig UI projects, the options compared, the proposed library, the testing strategy,
  risks and sources.
