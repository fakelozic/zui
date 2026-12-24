# The GPU plan

24 December 2026. It takes the place of the plan in the [first investigation](research-2026-12-24-gpu-ui.md#6-plan), after the
[security audit](research-2026-12-24-gpu-security.md). [Decision 0007](decisions/0007-one-locked-painter.md) has the
rules every step keeps to.

The aim: a window that costs its app about 2 MB, looks the same with a card and without, stays smooth at 4K,
and can't be read or spoiled by another app.

Each step ends with its gate, and stops there if the gate fails.

| | Step | Gate | State |
|---|---|---|---|
| 1 | **The lock.** `zui.os.confine` | A program locked in opens, reaches and starts nothing | done |
| 2 | **Shapes and the card.** `Maker`, `Gate`, `Card` | Every kind of drawing within 2 of 255 of the canvas, at five scales | done |
| 3 | **The painter.** `zui-painter`, `Link` | Two apps paint through a locked painter. A hostile third changes nothing for them | done |
| 4 | **Follow the canvas.** Letters on the grid, edges mixed by light, and boxes that move by parts of a pixel | `test-card` within 2 of 255 again | done |
| 5 | **A window.** `zui.run` shows the painter's pictures, if asked to | See below | next |
| 6 | **Other cards.** AMD and Intel | Steps 2 and 3 pass there. The list of calls grows only by what is needed | |
| 7 | **Which painter, when.** The card for large areas, the processor for small ones | Never slower than the better of the two by more than 0.3 ms, on five recorded sessions | |
| 8 | **Every app of the desktop.** Unit files, and one painter for internet apps | Six windows use less memory than on the processor today, or the reason to go on is speed at 4K alone | |
| 9 | **With our own compositor.** Scrolling and motion that go on while an app is busy | An app stopped for 200 ms still scrolls. The painter stays a process of its own | |

## Step 5, in detail

1. **The protocol.** `linux-dmabuf` with its feedback, in `zui.surface`: a `wl_buffer` from a `gpu.Handed`. The app sets a bit for
   each layout the compositor can show. If the compositor uses another card than the painter (`Link.device`), stay on
   the processor.
2. **When to show it.** First simply: the app waits for the fence in its loop, then commits. Then with `linux-drm-syncobj`, so the
   compositor waits instead. The painter makes the timeline and hands over its file, so the app still needs no card.
3. **Two painters, one window.** A frame from the processor after `refused` or `gone` goes into a shared-memory buffer, the next
   one may come from the card. No frame is lost, and no size is wrong while a window is dragged larger.
4. **Resizing.** New pictures in steps of 64 pixels, cut to size by the viewport, so that a drag doesn't ask for new memory each frame.

Gate: on a virtual KWin first, so that nothing jumps about on anyone's screen, then on KWin, Mutter and Hyprland:

- the picture on the screen is the canvas's, within 2 of 255;
- the app holds 3 MB or less of its own, and an app that doesn't ask for the card loads nothing new;
- at 4K a scrolled page is done in 3.5 ms (p95) at a slow clock;
- killing the painter in the middle of a drag costs no window and shows no wrong frame;
- at rest neither the app nor the painter wakes.

## Before the first app on the internet

This is a track of its own, and doesn't wait for step 9. Section 5 of the audit has the reasons.

1. `os.confine` for an app: a folder it may use, connections opened before the lock or handed over.
2. A small example that fetches one page: one process for the network, one for the window, each locked in.
3. A second painter for such apps.
4. Someone who didn't write it tries to break it.

## What would end this

- The card's pictures can't be kept within 2 of 255 without the shader growing into a second canvas.
- A usual driver needs so many calls that the lock means little.
- Steps 5 and 7 show no gain that a person can see or a battery can feel. Then `zui.gpu` stays what it is now, a module
  that no app has to carry.
