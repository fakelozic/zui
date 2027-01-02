# A GPU painter for zui

24 December 2026 · zui `acc627d`, [GPUI c267f389](https://github.com/zed-industries/gpui/tree/c267f389bcaee615f712d2dfcd9c6154471852d7)
and [Rune fe9b5cfd](https://github.com/anomalyco/rune/tree/fe9b5cfd5409a32d66958d3ecad4645197ae2c75).
The question was how zui could have a better GPU UI than the toolkits people use today, without spending
the computer's memory on it. Nothing here changes zui. The plan is a proposal, and the gate in
[NEXT_PLAN](https://github.com/fakelozic/zui/blob/180c2ac/NEXT_PLAN.md) for a GPU tier is still not met (section 7).

Labels used below. **Measured** means a trial program ran it on one PC (section 8 says how).
**Source** means read in the project's own code or documents. **Proposal** means neither.

**Start here.**

1. **Don't give every app its own GPU context.** That is what GPUI and Rune do. Here it cost an app
   44 MB of its own memory. An app that sent its shapes to one shared painter used 1.9 MB, and the painter
   used 43 MB once, for all of them (measured).
2. **Keep shapes between frames.** The GPU alone left most of the work on the processor. With text shapes
   kept, the app's part of a scrolled page fell from 4.2 ms to 0.4 ms at the same slow clock (measured).
3. **Keep the CPU painter.** It ties with the GPU on small changes, and on scrolling at 1080p. It
   needs no driver, and it is the reference the GPU has to match.
4. **The GPU wins by area.** At 4K, scrolling took 1.5 ms instead of 5.4, and a fade over the whole
   window 1.5 ms instead of 25 (measured). On a 1080p screen at 60 Hz few people would see a difference.
5. **The two painters can look the same.** On three of zui's examples at four scales, no colour channel
   differed by more than 2 of 255 (measured).

## 1. What the others do

| | Where it draws | What it redraws | Between frames |
|---|---|---|---|
| GPUI | A GPU context in each app | [Clears the window](https://github.com/zed-industries/gpui/blob/c267f389bcaee615f712d2dfcd9c6154471852d7/crates/gpui_renderer_wgpu/src/wgpu_renderer.rs#L1537) and draws all of it. No damage tracking found | Builds the scene again |
| Rune | A GPU context in each app, and the first frames [on the processor](https://github.com/anomalyco/rune/blob/fe9b5cfd5409a32d66958d3ecad4645197ae2c75/crates/rune-host/src/window/cpu_first.rs#L133-L146) | Parts, from a [kept copy of the window](https://github.com/anomalyco/rune/blob/fe9b5cfd5409a32d66958d3ecad4645197ae2c75/crates/rune-core/src/gpu_resources.rs#L51) | Keeps that copy, up to a size |
| Slint (Skia) | A GPU context in each app, or the processor | [Parts](https://docs.rs/crate/i-slint-core/latest/source/partial_renderer.rs) on the processor; off by default on the GPU | Keeps its item tree |
| GTK 4 | A GPU context in each app | [Parts](https://gitlab.gnome.org/GNOME/gtk/-/raw/main/gsk/gpu/gskgpurenderer.c), and skips what is covered | Keeps render nodes |
| Chromium | One GPU process for all tabs | Tiles that changed | Keeps paint operations; [glyphs cross once](https://skia.googlesource.com/skia/+/main/src/text/gpu/SkChromeRemoteGlyphCache.cpp) |
| Apple's Core Animation | [One render server](https://developer.apple.com/documentation/visionos/understanding-the-visionos-render-pipeline.md) for the system | Layers that changed | Keeps the layer tree, and moves it without the app |

All rows are from source or the projects' documents. Nothing in this table was run here.

- **Memory.** Rune publishes [its own figures](https://github.com/anomalyco/rune/blob/fe9b5cfd5409a32d66958d3ecad4645197ae2c75/ELECTRON.md#L96-L97)
  for Windows 11: 9.7 MB with the processor alone and 69.6 MB with an RTX 3080 Ti. A bare Direct3D
  frame takes 60.2 MB of that. The driver is the cost, not the toolkit, so a leaner toolkit can't avoid it.
- **Battery.** Zed's [November 2026 post](https://zed.dev/blog/this-month-in-gpui-2026-11) names the lack of a
  retained mode as one reason for GPUI's power use. The same post says that drawing opaque boxes first
  with a depth buffer cut GPU time by 47–70%, and analytic paths took a frame from 19.7 to 3.8 ms.
- **Linux.** The systems that share a painter are a browser and closed desktops. One long search found no
  Wayland protocol for sending a scene to the compositor. That doesn't prove there is none.
  Arcan's [TPACK](https://www.github.com/letoram/arcan/wiki/TUI) sends packed text and is the nearest open relative.

## 2. What a GPU context costs

One process, NVIDIA's driver, a small offscreen context (measured):

| | Own memory | Time to open |
|---|---:|---:|
| EGL and GLES 3, shader compiled | 80.0 MB | 161 ms |
| The same, shader from the driver's cache | 28.6 MB | 58 ms |
| The same, with every EGL vendor loaded | 55.0 MB | 62 ms |
| Vulkan as far as a device, NVIDIA's driver only | 33.9 MB | 89 ms |
| Vulkan, every driver loaded | 58.2 MB | 107 ms |
| Mesa on the processor (llvmpipe) | 101 MB | 104 ms |

With six such processes started one after another, each had 16.3 MB of its own, as the driver's code is
shared. Each also held 32 MB of video memory, of which two 1080p buffers are 16.6 MB. So "80 MB an app" is
too harsh, but "free" is wrong too: six apps came to about 98 MB of memory and 192 MB of video memory, before
drawing anything of use. With zui's glyph cache and a page of text, one process had 44.3 MB.

Three rules follow for any painter here: use GLES 3 rather than Vulkan, load one EGL vendor, and
keep the compiled program on disk so that the driver's compiler isn't started.

## 3. How fast each design is

A page of code with 11,186 glyphs, at 60 frames a second, 1920 × 1080 (measured, headless). The cells are
medians, and the two columns are the clock the core happened to run at.

| Whole page painted again | Core at about 4 GHz | Core at about 1 GHz |
|---|---:|---:|
| zui's canvas, to finished pixels | 2.1–2.3 ms | 7.1–7.3 ms |
| GPU context in the app: its part | 0.9–1.0 ms | 4.3 ms |
| … to finished pixels | 1.2 ms | 4.6 ms |
| Shared painter: the app's part | 0.9 ms | 4.1 ms |
| … to finished pixels | 1.3 ms | 5.1 ms |

**Why two columns.** Runs differed up to fivefold. Counting cycles explained it: a slow and a fast run both
took 2.44 G instructions and about 1.2 G cycles, at 0.40 and 1.60 times the base clock of 2.5 GHz. An app
that works 1 ms in 16 looks idle to the processor's governor, so its core slows down. This is the
normal state of a UI, so budgets should be judged at the slow clock too. The clock was counted for the fast
column and for the scrolling below. For the slow column here it is inferred from the times.

Scrolling the same page by whole pixels:

| | Clock | 1080p, finished | 4K, finished | Core time a frame, 1080p | Core time a frame, 4K |
|---|---|---:|---:|---:|---:|
| zui today: pixels moved, new rows drawn (best case) | slow | 1.2–1.3 ms | 5.4–5.5 ms | 1.2–1.3 ms | 5.0–5.2 ms |
| Shared painter, shapes made again | slow | 4.9–5.0 ms | not run | 4.2–4.5 ms | not run |
| Shared painter, shapes made again | fast | 1.3 ms | 1.4–1.5 ms | 1.1 ms | 1.1 ms |
| Shared painter, shapes kept | slow | 1.4 ms | 1.5–1.6 ms | 1.1 ms | 1.1–1.2 ms |
| Shared painter, shapes kept | fast | 0.5–0.6 ms | not run | 0.3–0.4 ms | not run |

Core time adds the app and the painter. The first row leaves out finding what moved and drawing what
stands still over it, so it flatters zui.

- **At 1080p, scrolling is a tie.** Moving pixels is already good.
- **At 4K the GPU is 3.5 times quicker**, and takes a quarter of the core time.
- **Without kept shapes the GPU loses at 1080p scrolling.** Making every shape again each frame took nearly four
  times as long as what zui does now, at the same clock.

Bursts at a high clock, processor against GPU, to finished pixels (measured, 300 samples):

| | 1080p | 4K |
|---|---:|---:|
| Cards with shadows | 0.83 → 0.15 ms | 4.97 → 0.54 ms |
| Page of code | 1.70 → 0.95 ms | 5.36 → 1.24 ms |
| File list | 1.47 → 0.20 ms | 7.69 → 0.36 ms |
| Page fading over the whole window | 5.88 → 1.59 ms | 24.9 → 1.48 ms |
| A 400 × 40 change | 0.01–0.05 → 0.02–0.06 ms | 0.02–0.08 → 0.02–0.05 ms |

**The compositor pays as well.** Pixels painted by the processor still have to be sent to the card. For a whole
window that took 0.4 ms of core and 1.0 ms in all at 1080p, and 5.3 and 6.4 ms at 4K (measured).
A GPU buffer skips that step. zui's own timings never show it, because another process does it.

## 4. The design

**Proposal.** One painter process holds the only GPU context. An app has none, and doesn't load the driver.

```
app                                painter                       compositor
draw.List → shapes, kept by run    atlas, kept shapes            Wayland
glyph masks, each once        ───► checks, draws, fences    ───► dmabuf + timeline
     shared memory                      GPU buffer
```

- **What crosses.** Shapes of 64 bytes, and one mask for each glyph the painter hasn't seen. A frame was
  3–699 KB against 8.3 MB of pixels at 1080p. Never a font file, a path to a file or a pointer.
- **What is kept.** A run of text keeps its shapes under the fingerprint that `Damage` already works out.
  When it only moves, the app sends an offset. When nothing changes, nothing is sent and nobody wakes.
- **What is drawn.** Only the damage, as now. Opaque boxes go first, front to back, where overdraw is high.
- **When it runs.** The painter starts when a window needs it, and leaves after some seconds of rest. Until it
  is ready, and whenever it is gone, the app paints on the processor. A desktop at rest then pays nothing.
- **Which painter.** The app chooses for each frame. Small damage stays on the processor at any size.
  Large areas, 4K scrolling and whole-window motion go to the GPU.

**It can work on today's desktops.** On KWin, every step an app needs passed without root and without
libwayland: a render node, a GBM buffer in the card's own layout, a dmabuf, a fence and a timeline
point, with the right pixel at the end (measured). Showing such a buffer in a window, and passing one
between processes, weren't tried.

**It can go further where the compositor joins in.** A compositor that is itself the painter needs no
buffer for each window. It can also carry on a scroll or an animation while the app is busy, and place the
pointer's latest position just before the frame. That is what Core Animation gives Apple's systems, and
what no toolkit alone can do.

## 5. Where this would be better, and how sure that is

| Claim | State |
|---|---|
| Less memory for each app: about 2 MB instead of 44 | Measured, on NVIDIA, against our own trial with a context in each app. GPUI and Rune weren't run here |
| Less work for each frame, by keeping shapes and drawing only damage | Measured for scrolled text. Other content is a proposal |
| No worse than the processor on small changes | Measured, by staying on the processor |
| The same picture with and without a GPU | Measured on three examples at 1×, 1.25×, 1.5× and 2×: 99.5–99.9% of pixels equal, the rest off by at most 2. Gradients, paths, dithering and emoji aren't in the trial |
| Works when the driver is missing or fails | Proposal, from keeping the CPU painter |
| Motion that goes on while the app is busy | Proposal; needs the compositor |
| Less power | Not measured. Fewer cycles suggest it, no more |

Two pieces are worth taking for looks. [Slug's](https://raw.githubusercontent.com/EricLengyel/Slug/main/README.md) way of
drawing curves straight from their outlines keeps icons and large text sharp at any size, and its patent was
[given to the public](https://terathon.com/blog/decade-slug.html) in March 2026. Raph Levien's
[blurred rounded box](https://raphlinus.github.io/graphics/2020/04/21/blurred-rounded-rects.html) is quick, but
it is an approximation, so it has to pass the comparison with zui's exact shadow first.

## 6. Plan

**This plan is out of date:** [the GPU plan](../gpu-plan.md) takes its place, after the
[security audit](research-2026-12-24-gpu-security.md). Step 2, the process of step 3 and the sharing of
step 4 are built, though no window shows them yet. Step 5 is dropped as it is written here: the painter stays a process of its own.

Each step stops if its gate fails. Each is useful without the next.

| | Step | Gate |
|---|---|---|
| 1 | **Keep shapes.** Text runs keep their glyph positions between frames, for the CPU painter too | Same bytes as a full redraw. No allocation in a steady frame. Less core time on a page of text, or it goes no further |
| 2 | **`zui.gpu`, offscreen and opt-in.** GLES 3, reading the same `draw.List`: gradients, paths, dithering, emoji, images, blur | Every golden within 2 of 255 at four scales. `hello` still ≤ 3 MB and opens no GPU library |
| 3 | **A painter process and one test window** on KWin, Mutter and Hyprland | App ≤ 3 MB of its own. Painter ≤ 45 MB. Finished p95 ≤ 3.5 ms at 4K, slow clock. Killing the painter costs no window: the next frame comes from the processor |
| 4 | **Sharing.** Several apps, a cap for each, leaving at rest | Six windows use less memory than six contexts. An app can't read another's shapes or glyphs. Random bytes in the shared memory never crash the painter |
| 5 | **In the compositor**, for a desktop that owns one | An app stopped for 200 ms still scrolls smoothly, checked with presentation feedback |
| 6 | **Looks and speed.** Curves from outlines, opaque boxes first | Side-by-side pictures at four scales, and GPU time |

Step 1 needs no GPU and tests the idea that mattered most, so it comes first. Making the page's shapes took 0.77 ms of
a 1.70 ms repaint in bursts, so that is about the most the CPU painter could gain.

## 7. Risks and limits

- **The gate.** NEXT_PLAN asks for a physical measurement that shows the CPU path over budget, or an app that needs a GPU.
  At the slow clock a whole 1080p page took 9 ms (p95) against a budget of 2 ms, but that is headless, and
  real frames seldom repaint everything. The evidence points to a 4K or 144 Hz screen. The PC used
  has neither.
- **One painter, one failure.** If it crashes, every window loses it at once. That is why the CPU painter stays.
- **Security.** The painter sees what every window shows, as a compositor does, and reads memory that apps can change
  while it reads. It has to copy first, then check every number.
- **Two painters to keep alike.** Each change to the canvas needs its twin in the shader. The goldens have to run on both.
- **One card.** Only NVIDIA's driver was tested. Intel's and AMD's Mesa drivers use memory differently, and on
  a shared-memory GPU the upload costs less. Repeat section 2 there before step 3.

## 8. How this was checked

An i5-12400F with an RTX 3060, driver 620.85.02, KWin on Wayland, one 1920 × 1080 screen at 60 Hz. Trial programs in Zig
0.17.1 (ReleaseSafe) used a clean copy of zui at `acc627d` and drew offscreen; nothing was shown on the screen.
They live outside this repository. "Finished" is the time from the start of the app's work to
the GPU's fence. Own memory is `Private_Clean` + `Private_Dirty` in `smaps_rollup`. The CPU rows
include no upload to the card. Paced runs were repeated three times or more. Clock ratios are user-space
cycles over reference cycles, for a whole run.

The trial painter is about as simple as one can be. It keeps only text that moves up or down, its atlas has one size, and
it leaves out what section 6, step 2 lists.
