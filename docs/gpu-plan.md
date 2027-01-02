# The GPU plan

24 December 2026. It takes the place of the plan in the [first investigation](archive/research-2026-12-24-gpu-ui.md#6-plan), after the
[security audit](archive/research-2026-12-24-gpu-security.md). [Decision 0007](decisions/0007-one-locked-painter.md) has the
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
| 5 | **A window.** `zui.run` shows the painter's pictures, if asked to | See below | done, NVIDIA only |
| 6 | **Other cards.** AMD and Intel | Steps 2 and 3 pass there. The list of calls grows only by what is needed | |
| 7 | **Which painter, when.** The card for large areas, the processor for small ones | Never slower than the better of the two by more than 0.3 ms, on five recorded sessions | Today the app decides |
| 8 | **Every app of the desktop.** Unit files, and one painter for internet apps | Six windows use less memory than on the processor today, or the reason to go on is speed at 4K alone | |
| 9 | **With our own compositor.** Scrolling and motion that go on while an app is busy | An app stopped for 200 ms still scrolls. The painter stays a process of its own | |

## Step 5, as it came out

`zui.run` takes `.card`, and `src/run/card.zig` decides who paints. [The GPU painter](concepts/gpu.md#who-paints) says how. Against the gate, on 1 January 2027 with an
RTX 3060, in private windows on KWin, Mutter and ryo-cage:

| Gate | Came out |
|---|---|
| The picture on the screen is the canvas's, within 2 of 255 | Yes, on KWin, for a list and for photos, in a small and in a large window |
| The app holds 3 MB or less of its own | 1.5 MB, and 2.3 MB of the program itself that the kernel can drop, in a window of 3000 × 1700 |
| A scrolled page at 4K is done in 3.5 ms (95 of 100) | Yes, 3.4 ms, in a window of 3840 × 2160 (by the processor 4.7) |
| Killing the painter in the middle of a drag costs no window and shows no wrong frame | Yes: 45 ms without a new picture, nearly all of it until NVIDIA's driver lets go of the process |
| At rest nobody wakes | Yes, 0 times in 5 seconds, on KWin and on Mutter |

Not done: `linux-drm-syncobj`, by which the compositor would wait for the card instead of the app. The app waits in its loop, and the longest pause between two pictures of a scrolled page was the processor's, 22 ms. Hyprland was not tried.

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
