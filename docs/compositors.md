# Compositors

zui is for every Wayland desktop. It is tried on **KWin 6** (Plasma), **Mutter** (GNOME) and **ryo-cage** (RyOS); what is said of
**Hyprland 0.57** comes from apps of 2026 that ran there. They differ in which protocols they offer and in a
few readings of the same protocol. This page lists every difference zui knows about and what zui
does about it.

Each point says where it was seen. "Seen in <app>" means the app's own tests or use on a real
compositor showed it, before the code moved into zui; zui's code keeps the app's fix, and zui's
own tests check that fix against the scripted compositor only. "Read in the code" means it comes
from a comment or a check in the apps' code, without a test on a real compositor we know of.

## What each one offers

| Protocol | KWin 6 | Hyprland 0.57 | Mutter | ryo-cage | zui without it |
|---|---|---|---|---|---|
| `xdg-decoration` (server-side title bar) | v2; zui binds v1 (sandbox) | not checked | **no** (sandbox) | v1 | `decorations == .client`: the app draws its own frame |
| `wlr-layer-shell` (panels, overlays) | v5; zui binds v4 (sandbox) | yes | **no** (sandbox) | v4 | no layer surfaces (`display.layer_shell == 0`) |
| `ext-session-lock` | **not offered in the sandbox**, with or without KWin's lock screen | yes | **not offered in the sandbox** | v1 | no lock screen (`display.lock_manager == 0`) |
| `ext-background-effect` (blur) | v1; headless says it doesn't blur (sandbox) | not checked | v1, and says it blurs (sandbox) | v1 | `setBlur` does nothing; glass is just see-through |
| `wp-fractional-scale` + `wp-viewporter` | v1 + v1 (sandbox) | not checked | v1 + v1 (sandbox) | v1 + v1 | the whole-number scale |
| `xdg-output` | v3 (sandbox) | not checked | v3 (sandbox) | v3 | names from `wl_output` v4; sizes from the mode |
| `wp-cursor-shape` | v2 (sandbox) | not checked | v2 (sandbox) | v1 | the cursor can only be hidden or left as it is |
| `primary-selection` (the middle button pastes) | v1 (sandbox); not offered when the person switched it off | not checked | v1 (sandbox); `dbus.look.Look.middle_paste` says whether they want it, and newest GNOME says no from the start | v1 | nothing is picked and nothing pasted |
| `xdg-shell`, `wl_seat` | v6, v11 (sandbox) | not checked | v7, v10 (sandbox) | v6, v9 | (required) |

Sources: "(sandbox)" means `wayland-info` (the versions offered) and zui's own `examples/probe`
(the versions zui binds) ran on headless KWin 6.8.4 (`kwin_wayland --virtual`) and headless
Mutter 51.1 (`mutter --headless`), in `examples/sandbox.sh`, on 2026-12-09. A headless
compositor may offer less than a real session. ryo-cage's column is from `wayland-info` on 2027-01-02. KWin offered no session lock either way: run
with `--no-lockscreen` as lull's sandbox does, or with its lock screen kept
(`ZUI_KWIN_LOCKSCREEN=1`). The rest: lull's glass needs layer shell and a viewporter from KWin,
and tape gets blur there; lull found that Mutter draws no title bar ("GNOME has no title bar for
lull"). "Not checked" means nobody has looked yet.

## Desktops that are too old

zui starts on KDE 6, GNOME 46, wlroots 0.18 (sway and others), Weston 13, COSMIC, Hyprland 0.57 and what came after them. From a desktop that
offers less than this, `Display.init` or `Seat.init` fails with `error.TooOld`, and `zui.run` writes what was too old on stderr:

| Protocol | Oldest version | What zui needs from it |
|---|---|---|
| `wl_compositor` | 4 | telling in device pixels what changed (`damage_buffer`) |
| `xdg_wm_base` | 3 | a menu that moves, and stays on the screen when its window does |
| `wl_seat` | 5 | which events of the pointer belong together (`frame`) |
| `wl_output` | 3 | giving a screen back that was pulled out (`release`) |
| `wl_data_device_manager` | 3 | how a drag ended |

A layer shell older than version 4 counts as none. The versions of these desktops were read in their code, except KWin 6.8, Mutter 51 and ryo-cage, which
were run. The one known to be too old is WSLg, the Linux windows on Windows: it is built on Weston 9 of 2020, with `xdg_wm_base` 1.

## Differences zui handles

### KWin reads the blur region from the window geometry

KWin 6.8 reads an `ext_background_effect` blur region relative to the window geometry
(`xdg_surface.set_window_geometry`), not to the surface as the protocol says, and cuts it to
the window. A window with a shadow margin around it would get its blur shifted by the margin.
`Toplevel.setBlur` takes the margin off when the display is KWin (it offers
`org_kde_kwin_blur_manager` or `org_kde_plasma_shell`), and only then. Seen in tape
(`kwin_blur.py`, 9/9, 2026-12-07).

### Mutter wants a client-side frame

Without `xdg-decoration` a window has no title bar unless it draws one. `Toplevel` reports
`decorations == .client` and offers the pieces a frame needs: a `margin` for a shadow (the
surface grows around the window, see [Surfaces](concepts/surfaces.md)), `move`, `resize` and
`showMenu` after a press. `Chrome` puts them together for a window without a title bar: rounded
corners, resize grips and moving. Seen in lull and tape.

### A desktop that draws every window's corners and edge

Some desktops round every window and draw a line around it. A window that did the same would show two
curves that never quite meet. No protocol says so, therefore such a desktop sets `ZUI_EDGES=desktop` in the
environment of its apps. Then `Display.frames` is set, and `Chrome` cuts no corners and draws no outline; the
edges still resize. Seen with Ghost Kitty and Glance on RyOS (2026-12-27).

### Frame callbacks stop for hidden windows

A compositor may stop sending frame callbacks to a window nobody can see. zui's unseen rule
(see [Surfaces](concepts/surfaces.md)) says so after one second, and xdg-shell version 6's
`suspended` state says it earlier. Read in the code (lull's window).

### Buffers come back on the next commit (KWin)

KWin keeps a committed `wl_shm` buffer until a later commit replaces it, then releases it. Mutter
copies shared-memory buffers at commit and releases each one at once. So a window needs two
buffers to draw while one is shown, and zui won't make a surface with fewer. It uses two by
default and tracks what each missed (buffer age). The scripted compositor can release on
replace, at once, or never. Measured: a window with one buffer and no frame callbacks drew 1 of
20 frames on headless KWin 6.8.4 and 20 of 20 on headless Mutter 51 (zui review 2026-12-12).

### The first configure can wait in the buffer

A roundtrip returns at its own answer; a configure that came right behind it stays in the read
buffer with the socket quiet. lull's glass on KWin never drew because of this. zui's loop hands
out buffered messages before every update. Seen in lull (2026-12-08).

### KDE's Show Desktop hides layer surfaces by namespace

During Show Desktop, KWin keeps layer surfaces whose namespace is "dock" and hides the others.
lull's glass names itself "dock" for this. Read in the code (lull's glass).

### Hyprland gives an on-demand layer's focus away at once

On Hyprland, a layer surface with `on_demand` keyboard focus loses it to the window under the
pointer straight away. ryos's launcher takes `exclusive` focus instead, and puts an invisible
full-screen "catcher" below it, so a click outside closes the launcher instead of reaching a
window. Seen in ryos.

### A dead lock client leaves the session locked

If the lock screen's process dies while locked, the session stays locked (the protocol demands
it). Hyprland then shows "the lockscreen app died" until a new lock client takes over
(`allow_session_lock_restore`). Never let a script kill a running lock screen. Seen in ryos
(2026-12-08).

### Virtual KWin without a graphics card sends no frame callbacks

Without one `kwin_wayland --virtual` doesn't composite, so it never answers a frame callback. zui's probe
saw its window and layer bar configured and drawn, with no protocol error, but no callback in
five seconds; `es2gears_wayland` drew no frames there either. zui's unseen rule calls such a
surface unseen after a second. Give the sandbox the card (`CARD=1 sh examples/sandbox.sh kwin …`) and it composites and answers them; or test
on headless Mutter, which does so without one. Seen with zui's probe (2026-12-09); lull's testing notes say the same.

Why: without a render device KWin 6.8.4 has no compositor to run. Its log says "Found no render
device!", `KWIN_COMPOSE=Q` (QPainter) is refused by the virtual backend, and KWin nested in a
headless Mutter refuses it too ("zwp_linux_dmabuf_v1 v4 or newer is needed", then it quits). So
no frame callback timing can come from KWin in the GPU-less sandbox (2026-12-13).

It still handles windows: configures, `suspended`, buffer releases and interactive resizes all
work there. Since it never answers a callback, a client that asks for a new one with each frame
keeps every id: zui did, and ran out of its 512 ids during a resize. It now never has more than
one callback out (see [Surfaces](concepts/surfaces.md#frame-pacing-and-the-unseen-rule)).

### KWin sends a size for every pointer event of a resize

During an interactive resize KWin 6.8.4 sends a configure for every pointer event: 1,994 new
sizes from 2,000 moves at 1,000 a second, also to a window that acks and never commits. Mutter
51 waits: one new size per frame callback, at 60 and at 144 Hz. `Options.pace_resize` makes
the extra sizes wait for the callback. A KWin that composites does the same: 650 to 800 sizes a second at 60 Hz
([measured](concepts/surfaces.md#interactive-resizing), 2027-01-02). Seen with zui's probe on virtual KWin and headless Mutter,
pointer driven by `org_kde_kwin_fake_input` and Mutter's remote desktop (2026-12-13).

### KWin suspends a minimised window and gives back the spare buffer

Minimised through `xdg_toplevel.set_minimized`, a window on virtual KWin 6.8.4 gets a configure
with `suspended` at once, and the buffer it isn't showing is already released. Restored (by a
KWin script), `suspended` goes. What `Options.reclaim_hidden_ns` needs, in each of 100 rounds at
1001×701 and at 1200×700 (2026-12-13). Mutter releases every buffer at once (see above).

### KWin rounds no surface under the window's own

KWin 6.8.4 rounds the lower corners of a window that has its title bar, with the subsurfaces in it. For a subsurface *under*
the window's own surface it leaves the height of the title bar out when it works out where the corner is
(`ItemRendererOpenGL::createRenderNode`), so those stay square and stick out. Over the window's own surface they are rounded.
Mutter wants the opposite: it sends no frame callbacks for a surface that is wholly covered.
[The strips example](../examples/strips/strips.zig) puts its surfaces over the window's own on KWin and under it elsewhere
(seen in a sandbox, 2026-12-31).

### Headless Mutter drops each virtual device's first event

In a sandbox, headless Mutter's remote desktop drops the first event of each virtual input
device while it creates it. A test should spend one move and one key first. Seen in lull's
desktop tests.

### Popups

Menus and tips (`surface.Popup`) were tried on KWin 6.8.4, Mutter 51.1 and ryo-cage in a sandbox (2027-01-01). All three
turn a menu to the other side at the screen's edge, close it on a click elsewhere, and place it by its window geometry
without its shadow. What differs:

- KWin fades a closed menu out by itself, Mutter and ryo-cage don't.
- ryo-cage from before 2026-12-26 took no notice of a popup's window geometry, and put it off by the width of its shadow.
- A popup that wants the keyboard must name a click or key press the compositor remembers. Without one zui opens the menu
  without asking for the keyboard, since the compositor would close it at once.

## Not known yet

- What zui has run on: a KDE Plasma desktop, through the apps built on it (lull, and ryos's file
  manager, picture viewer and calculator), and headless KWin 6.8.4 and Mutter 51.1 in the
  sandbox. In the sandbox, the probe's window (both), layer bar and catcher (KWin) were configured
  and drawn with no protocol error, and the window's frame callback came back on Mutter. It
  has not run on Hyprland. The session lock runs on ryo-cage (RyOS's lock screen); KWin and Mutter don't offer it. The other points above come from the apps zui was taken from.
- KWin configured the probe's window at 240×150 when it asked for 240×120; Mutter kept
  240×120. Why is not known yet.
