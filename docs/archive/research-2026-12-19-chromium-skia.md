# Chromium and Skia lessons for zui

19 December 2026 · [Chromium 70cd5c0c](https://github.com/chromium/chromium/tree/70cd5c0c85b881165675295605d16399d9adfdca),
whose [DEPS](https://github.com/chromium/chromium/blob/70cd5c0c85b881165675295605d16399d9adfdca/DEPS#L340) pins
[Skia 96b378e2](https://github.com/google/skia/tree/96b378e236a65388ab09a2db49d266142c6506ac), and zui `83ad206`.
This study looks at three areas: Skia's CPU raster, Chromium's compositor (cc, Viz and the Wayland
backend), and the native `ui/views` widgets. It follows the [LVGL](research-2026-12-19-lvgl.md),
[Gio](research-2026-12-19-gio.md) and [Rune follow-up](research-2026-12-19-rune-interaction.md) studies.
Nothing here changes zui. The recommendations are experiments with gates, not decisions.

Labels used below. **Source** means read in the upstream file at the pinned revision.
**Measured** means a probe ran it (section 8 says how). **Proposal** and **hypothesis** mean neither.

**Start here.**

1. Keep zui's exact blend. In an exhaustive test of premultiplied colours over opaque pixels,
   Skia's legacy x86 row kernel differed from exact rounding by one in 23.7% of channel results.
   Skia's NEON kernel and zui on both architectures were exact across all 25,264,128 results.
2. Try Skia's colour layout in Zig before considering assembly. The exact `@Vector` prototype
   cut blending time by 25% on a cached row. Its effect on a complete UI frame is unknown.
3. Catch up a stale buffer by copying from the last one shown, as Chromium's Wayland software path
   does, but copy only what this frame won't repaint. That cut pixel time by 14–17% when one card
   changed. Scrolling stayed within 5% and a blinking caret cost an extra 0.4–0.6 µs.
4. For M4, latch a scroll gesture to one scroll area, as cc does. Chromium's tests contradict the
   earlier plan to pass a nested area's leftover distance to its parent mid-gesture.
5. For M5, copy views' undo merging and its tests, but bound the history. On Linux views deletes
   one code point with Backspace and a whole grapheme with Delete.

## 1. Skia's CPU raster

### Which code blends a pixel

Two paths draw into 32-bit pixels. [`SkBlitter::UseLegacyBlitter`](https://github.com/google/skia/blob/96b378e236a65388ab09a2db49d266142c6506ac/src/core/SkBlitter.cpp#L658-L693)
keeps the old hand-tuned blitters for premultiplied `kN32` pixels with source-over, no dither,
no 3D mask and, for a plain colour, an sRGB colour space. Everything else goes to the
[raster pipeline](https://github.com/google/skia/blob/96b378e236a65388ab09a2db49d266142c6506ac/src/core/SkBlitter.cpp#L761-L797)
(source). zui's case, an opaque or premultiplied 8-bit window with source-over, is the legacy case.

The legacy blitters call [`SkBlitRow::Color32`](https://github.com/google/skia/blob/96b378e236a65388ab09a2db49d266142c6506ac/src/core/SkBlitRow_D32.cpp#L541-L561)
for a colour over a run and [`blit_row_s32a_opaque`](https://github.com/google/skia/blob/96b378e236a65388ab09a2db49d266142c6506ac/src/opts/SkBlitRow_opts.h#L164-L241)
for a row of premultiplied source pixels. Both are function pointers. At start-up
[`Init_BlitRow`](https://github.com/google/skia/blob/96b378e236a65388ab09a2db49d266142c6506ac/src/core/SkBlitRow_opts.cpp#L27-L44)
swaps in a copy of the same source compiled for Haswell-class CPUs (AVX2, BMI, F16C, FMA) when
the binary's baseline is lower and [`SkCpu`](https://github.com/google/skia/blob/96b378e236a65388ab09a2db49d266142c6506ac/src/core/SkCpu.h#L41-L43)
finds them. [`SkOpts::Init`](https://github.com/google/skia/blob/96b378e236a65388ab09a2db49d266142c6506ac/src/core/SkOpts.cpp#L57-L90)
does the same for the raster pipeline. Chromium turns AVX-512 on or off by build flag
([skia/BUILD.gn](https://github.com/chromium/chromium/blob/70cd5c0c85b881165675295605d16399d9adfdca/skia/BUILD.gn#L93-L98)).
On ARM, Skia [defines NEON for every 64-bit chip](https://github.com/google/skia/blob/96b378e236a65388ab09a2db49d266142c6506ac/include/private/SkFeatures.h#L167-L170),
so there is nothing to dispatch (source).

### Rounding: what each kernel computes

Correct source-over on bytes is `s + d × (255 − sa) / 255`, rounded. The kernels differ only
in how they divide by 255.

- **zui.** [`color.mul255`](../../src/draw/color.zig#L155-L158) computes `t = d·k + 128`, then
  `(t + (t >> 8)) >> 8`, which is correctly rounded; [a test](../../src/draw/color.zig#L204-L209)
  checks all 65,536 inputs. The vector [`overWords`](../../src/draw/canvas.zig#L913-L923) does the same
  per byte, with a saturating add.
- **Skia legacy, x86 and the scalar tail.** [`SkPMSrcOver_AVX2`](https://github.com/google/skia/blob/96b378e236a65388ab09a2db49d266142c6506ac/src/opts/SkBlitRow_opts.h#L25-L68)
  says so in its comment: it uses `d × (256 − sa) >> 8`, "to within a bit". SSE2 and the scalar
  [`SkPMSrcOver`](https://github.com/google/skia/blob/96b378e236a65388ab09a2db49d266142c6506ac/src/core/SkColorPriv.h#L145-L160)
  do the same. [`SkAlpha255To256`](https://github.com/google/skia/blob/96b378e236a65388ab09a2db49d266142c6506ac/src/core/SkColorPriv.h#L29-L34)
  explains the `+ 1`: it keeps an opaque destination opaque. `blit_row_color32` uses the same trick
  on every CPU ([source](https://github.com/google/skia/blob/96b378e236a65388ab09a2db49d266142c6506ac/src/opts/SkBlitRow_opts.h#L243-L276)).
- **Skia legacy, NEON.** [`SkMulDiv255Round_neon8`](https://github.com/google/skia/blob/96b378e236a65388ab09a2db49d266142c6506ac/src/opts/SkBlitRow_opts.h#L92-L116)
  rounds correctly with `vraddhn` and `vrshr`, so ARM gets exact results from the same call.
- **Skia raster pipeline (8-bit "lowp").** [`div255`](https://github.com/google/skia/blob/96b378e236a65388ab09a2db49d266142c6506ac/src/opts/SkRasterPipeline_opts.h#L5832-L5873)
  is exact on NEON and `(v + 255) >> 8` elsewhere; `div255_accurate` is exact everywhere.
  [Source-over uses the accurate one](https://github.com/google/skia/blob/96b378e236a65388ab09a2db49d266142c6506ac/src/opts/SkRasterPipeline_opts.h#L6429-L6460)
  unless `SK_USE_INACCURATE_DIV255_IN_BLEND` is defined. Neither Skia's nor Chromium's build files
  at these revisions define it (searched). Coverage `lerp` still uses the fast `div255`.

The change came from Skia commit
[a5070bd](https://github.com/google/skia/commit/a5070bdfb3d7bdc7e1f001bdb3fc928fd35f0bb3) (2023,
crbug 145083). Repeated `dstout` blends with the approximate divide got stuck at alpha 1 instead of
reaching 0. So "approximate on AVX2, exact on NEON" is still true for the legacy row blends, and no
longer true for the raster pipeline's source-over. Earlier descriptions that don't make that
split are out of date.

**Measured.** The probe ran every valid premultiplied channel input: source alpha 0–255, source
channel up to that alpha, destination channel 0–255, on an opaque destination, with the colour
channels rotated so each lane sees every value. That is 8,421,376 pixel blends and 25,264,128
channel results per kernel. zui's own `canvas.over` and `canvas.overRow` ran from the source tree.
Skia's legacy kernels were copied verbatim and compiled. Two raster-pipeline formulas were
transcribed by hand from the comments above.

| Kernel | Channel results off by one | Too high / too low | Mean error |
|---|---:|---:|---:|
| zui `over` and `overRow` (8 lanes on x86-64-v3; 4 lanes on aarch64) | 0 | 0 / 0 | 0 |
| Skia pipeline source-over, `div255_accurate` (transcribed) | 0 | 0 / 0 | 0 |
| Skia pipeline `div255` off NEON (transcribed; not used for source-over by default) | 8,482,722 (33.6%) | 8,312,817 / 169,905 | +0.32 |
| Skia legacy scalar, SSE2 and AVX2 (verbatim) | 5,981,238 (23.7%) | 968,091 / 5,013,147 | −0.16 |
| Skia legacy NEON (verbatim, aarch64 under qemu) | 0 | 0 / 0 | 0 |

No kernel was ever off by more than one, and none changed an opaque destination's alpha. The x86
and aarch64 builds printed the same counts for every kernel they share. So Skia's legacy row blend
gives different bytes on a PC and a phone for about a quarter of channel results, mostly one
step darker on the PC. zui's [goldens run on the phone](../../CONTRIBUTING.md) and must match the PC's
bytes, so zui can't adopt the approximation without giving that up.

The probe also iterated one colour over its own result until it stopped changing, as a trail drawn
without clearing would. Every formula stalls short of the true colour when alpha is tiny: exact
rounding ended more than one step away in 7,778 of 65,278 runs, the pipeline's fast divide in
11,569 and the legacy formula in 9,049. That is a property of 8-bit storage, not of one formula.
zui avoids it by clearing every dirty rectangle before replay ([replay.zig](../../src/draw/replay.zig#L95-L114)).

### Blend time by colour layout and rounding method

**Measured**, ns per pixel. Each figure is the median of three run medians of 1,000 samples after
100 warm-up passes, one core (`taskset -c 3`) of an i5-12400F, Linux 7.3.9, Zig 0.17.1 ReleaseSafe
with `-mcpu=x86_64_v3`. Skia's kernel was built by `zig c++ -O2 -mavx2`. Sources are random valid
premultiplied pixels; spans use one random translucent colour.

| Kernel | 1920 px row, cache-hot | 1920×1080 frame |
|---|---:|---:|
| zui `overRow` (exact) | 0.222 | 0.262 |
| zui's loop with Skia's `(d × (256 − sa)) >> 8` | 0.200 | 0.238 |
| Exact, red/blue and green/alpha in 16-bit lanes (probe) | 0.166 | 0.225 |
| Skia `SkPMSrcOver_AVX2`, verbatim (approximate) | 0.123 | 0.207 |
| zui `overSpan` (exact, one colour) | 0.153 | 0.157 |
| zui's span loop with Skia's approximation | 0.114 | 0.130 |
| Exact span, 16-bit lane layout (probe) | 0.144 | 0.147 |

Three runs agreed within 0.003 ns each. Exactness costs about 10% in zui's own loop shape. Most of
Skia's lead comes from its layout: it masks red/blue and shifts green/alpha into 16-bit lanes
instead of widening every byte. Written that way in `@Vector`, with wrapping operations where the
values provably fit, the exact kernel took 25% less time than today's `overRow` on a hot row and 14%
less time across a 1920×1080 buffer. It stayed exact on every input on x86 and aarch64. In a ReleaseFast build Skia's
kernel ran at 0.098, and zui's `overRow` was unchanged at 0.222, so bounds checks are not the
difference. Skia's own gain there presumably comes from the C++ build flags (not investigated).

These numbers are for the kernels alone. The canvas bench draws 20 shadowed cards in 1.085 ms
([drawing.md](../concepts/drawing.md#frame-times)). The [card scene](../../tools/bench_canvas.zig#L29-L43)
uses boxes and shadows. It never calls the [image path](../../src/draw/canvas.zig#L813-L824)
that uses `overRow`. An image benchmark is needed to measure that change in a complete frame.

### Runtime specialisation, `@Vector` and assembly

Skia compiles each `_opts.h` file once per CPU level and swaps function pointers at start-up.
zui instead picks its vector width at compile time with
[`std.simd.suggestVectorLength`](../../src/draw/canvas.zig#L870-L880), so one binary serves the CPU it
was built for. The Zig 0.17.1 language reference describes no per-function CPU feature attribute
(searched in the knowledge bank's copy). Skia's scheme would therefore take a separate compile step
per CPU level and a function-pointer table. Today that isn't needed. The RyOS apps are built on the
machine that runs them, and every aarch64 Android device has NEON. A package built for baseline
x86-64 would run the 4-lane SSE2 path. Its bytes are the same, since the tests compare vector and
scalar output, but its speed is unmeasured. Measure that before building a dispatch table.

**Hand-written assembly: no.** [NEXT_PLAN](https://github.com/fakelozic/zui/blob/180c2ac/NEXT_PLAN.md) already forbids it, and the evidence
agrees. The gap to Skia's intrinsics was the data layout, which `@Vector` expresses. Exactness and
equal bytes on x86 and ARM are easiest to keep with one source checked exhaustively on both
(lesson 2026-12-11 in the knowledge bank already found that Zig keeps float operations in order).
If a kernel ever needs an instruction the compiler won't pick, inspect the generated code of a
`@Vector` version first.

### Masks, glyphs, gradients, shadows and rounded shapes

**Blurred rounded boxes (source).** Blink paints `box-shadow` through a
[`cc::DrawLooper`](https://github.com/chromium/chromium/blob/70cd5c0c85b881165675295605d16399d9adfdca/third_party/blink/renderer/core/paint/box_painter_base.cc#L345-L352),
which [sets a normal blur mask filter](https://github.com/chromium/chromium/blob/70cd5c0c85b881165675295605d16399d9adfdca/cc/paint/draw_looper.cc#L28-L30).
On the CPU, Skia's [`drawRRect` tries `filterRRect` first](https://github.com/google/skia/blob/96b378e236a65388ab09a2db49d266142c6506ac/src/core/SkDraw.cpp#L899-L900),
and [`filterRRectToNine`](https://github.com/google/skia/blob/96b378e236a65388ab09a2db49d266142c6506ac/src/core/SkBlurMaskFilterImpl.cpp#L281-L452)
blurs the smallest box with the same corners plus a one-pixel stretch, caches it by
[radii, sigma and style](https://github.com/google/skia/blob/96b378e236a65388ab09a2db49d266142c6506ac/src/core/SkMaskCache.cpp#L37-L53),
and stretches the middle. Boxes of any size with the same corners and blur share one mask.

zui already does the stretching. Its [`ShadowTiles`](../../src/draw/canvas.zig#L1357-L1415) keep four
128 KiB tiles and repeat the straight middle. Their [key](../../src/draw/canvas.zig#L1400-L1409)
includes the shadow's width and height, so two cards of different heights build two tiles. That
key is deliberate. zui's shadow is an exact error-function formula, not a truncated blur, and the
cached path must give the same bytes as the direct path. A size-free key is exact only where the
far edge's contribution has saturated in f32. Experiment E4 checks whether misses happen at all
before anything changes.

**Glyphs (source).** Skia keys a glyph by its id and
[2 bits of subpixel position per axis](https://github.com/google/skia/blob/96b378e236a65388ab09a2db49d266142c6506ac/src/core/SkGlyph.h#L52-L70),
inside a strike per font, size and transform. The strike cache evicts least recently used strikes,
[at least a quarter of its bytes at a time](https://github.com/google/skia/blob/96b378e236a65388ab09a2db49d266142c6506ac/src/core/SkStrikeCache.cpp#L206-L250)
("no small purges!"). Chromium sets the limit to
[20 MiB on desktop and 1 MiB on Android](https://github.com/chromium/chromium/blob/70cd5c0c85b881165675295605d16399d9adfdca/skia/BUILD.gn#L216-L225).
zui keys by face, size in 1/16 px and quarter-pixel x offset, and
[empties the whole cache](../../src/text/cache.zig#L10-L18) when full. For one window's working set
that is enough; no change proposed.

**Shaped text (source).** Blink's [`NGShapeCache`](https://github.com/chromium/chromium/blob/70cd5c0c85b881165675295605d16399d9adfdca/third_party/blink/renderer/platform/fonts/shaping/ng_shape_cache.h#L145-L146)
keeps up to 2,048 runs of at most 30 characters and clears all of them when full. It never caches a
result that used a fallback font or `.notdef`. The canvas
[`FrameShapeCache`](https://github.com/chromium/chromium/blob/70cd5c0c85b881165675295605d16399d9adfdca/third_party/blink/renderer/platform/fonts/shaping/frame_shape_cache.cc#L15-L16)
is told when a frame ends and trims its LRU list to half past 32,768 entries. If zui ever caches
measured runs, mark entries by frame the same way so steady frames allocate nothing. The fallback
rule matters once zui gets font fallback.

**Gradients (source).** Skia interpolates unpremultiplied colours unless asked for
[premultiplied interpolation](https://github.com/google/skia/blob/96b378e236a65388ab09a2db49d266142c6506ac/src/shaders/gradients/SkGradientBaseShader.cpp#L508-L516),
and has a [two-stop stage](https://github.com/google/skia/blob/96b378e236a65388ab09a2db49d266142c6506ac/src/shaders/gradients/SkGradientBaseShader.cpp#L405).
zui's gradient span interpolates premultiplied colours ([`premulF`](../../src/draw/canvas.zig#L620-L650)),
which is what CSS specifies. Keep it.

**Borders (source).** The Rune study said Chromium pulls a box's fill in under an opaque border.
That is true: Blink [insets the background by half the border width](https://github.com/chromium/chromium/blob/70cd5c0c85b881165675295605d16399d9adfdca/third_party/blink/renderer/core/paint/box_painter_base.cc#L1150-L1183)
(a sixth for double borders). zui doesn't need it. It adds the fill's and the border's coverage of
each edge pixel and blends once ([`boxColor`](../../src/draw/canvas.zig#L1017-L1024)), so nothing fringes.

## 2. The compositor: invalidation, damage, occlusion and tiles

### Damage

cc's [`DamageTracker`](https://github.com/chromium/chromium/blob/70cd5c0c85b881165675295605d16399d9adfdca/cc/trees/damage_tracker.cc#L32-L90)
works per layer. A layer whose properties changed damages its old and new visible rectangles; an
unchanged layer damages only its repainted rectangles; a removed layer damages where it was. The
result for a surface is [one bounding rectangle](https://github.com/chromium/chromium/blob/70cd5c0c85b881165675295605d16399d9adfdca/cc/trees/damage_tracker.h#L66-L104).
A surface with a backdrop filter that moves pixels takes [its whole rectangle](https://github.com/chromium/chromium/blob/70cd5c0c85b881165675295605d16399d9adfdca/cc/trees/damage_tracker.cc#L520-L531)
as soon as damage underneath touches it. The test
[`VerifyDamageForBlurredSurface`](https://github.com/chromium/chromium/blob/70cd5c0c85b881165675295605d16399d9adfdca/cc/trees/damage_tracker_unittest.cc#L989-L1028)
grows damage by three standard deviations (15 px for sigma 5). zui's shadow reach is the same
(1.5 × the CSS blur, which is 2σ).

zui already does more. It finds damage by comparing fingerprints of every element
([damage.zig](../../src/draw/damage.zig#L178-L222)), finds swapped paint order, and keeps up to 64
rectangles. Nothing in cc argues for change. One case to keep in mind: an app effect that reads
neighbouring pixels (zui's `glow` dither reads its `near` mask, not the canvas) would need cc's
whole-area rule.

### Occlusion

cc tracks occlusion as [a single enclosed rectangle](https://github.com/chromium/chromium/blob/70cd5c0c85b881165675295605d16399d9adfdca/cc/trees/occlusion_tracker.cc#L401-L465):
the largest found so far, grown only when a new one shares a whole edge
([`SimpleEnclosedRegion::Union`](https://github.com/chromium/chromium/blob/70cd5c0c85b881165675295605d16399d9adfdca/cc/base/simple_enclosed_region.cc#L75-L120)).
A layer occludes only when it is fully opaque, has no gradient mask, keeps axis alignment, and is
larger than a minimum size. A rounded layer occludes only the
[rows between its corners, shrunk by one more pixel](https://github.com/chromium/chromium/blob/70cd5c0c85b881165675295605d16399d9adfdca/cc/trees/occlusion_tracker.cc#L29-L52),
"to avoid visual differences caused by rendering characteristics". The test
[`OcclusionTrackerTestMaskFilterOnLayer`](https://github.com/chromium/chromium/blob/70cd5c0c85b881165675295605d16399d9adfdca/cc/trees/occlusion_tracker_unittest.cc#L1025-L1060)
checks the exact rectangle.

For zui this supports the LVGL study's "find where painting can safely start" experiment, with two
rules: one rectangle is enough, and a rounded or bordered box occludes only its inner part, inset
by a pixel past its corners. zui's [`covers`](../../src/draw/replay.zig#L37-L53) is already stricter
(square corners, no border, no shadow). The same rule applies to `wl_surface.set_opaque_region`
([`setOpaqueRegion`](../../src/surface/surface.zig#L623-L631)) on a window with rounded corners: leave
the corner rows out.

### Partial raster, tile reuse and stale buffers

When content changes under a tile, cc makes a new tile that remembers the
[invalidated rectangle and the old tile's id](https://github.com/chromium/chromium/blob/70cd5c0c85b881165675295605d16399d9adfdca/cc/tiles/picture_layer_tiling.cc#L101-L131).
The tile manager then asks the pool for
[an unused resource that still holds the old content](https://github.com/chromium/chromium/blob/70cd5c0c85b881165675295605d16399d9adfdca/cc/tiles/tile_manager.cc#L1377-L1392).
The pool [adds the new invalidation to every resource holding that content and returns the one with the least to redraw](https://github.com/chromium/chromium/blob/70cd5c0c85b881165675295605d16399d9adfdca/cc/resources/resource_pool.cc#L342-L400).
That is zui's buffer age: [`Pool.acquire`](../../src/surface/shm.zig#L117-L131) already picks the
free buffer with least to catch up on, and [`BufferAge`](../../src/draw/damage.zig#L306-L337) keeps
each buffer's account. Partial raster [is off with MSAA](https://github.com/chromium/chromium/blob/70cd5c0c85b881165675295605d16399d9adfdca/cc/tiles/tile_manager.cc#L1984-L1991),
because the resolve ignores clips, and a partial raster of transparent content
[clears only the playback rectangle](https://github.com/chromium/chromium/blob/70cd5c0c85b881165675295605d16399d9adfdca/cc/raster/raster_source.cc#L70-L120).
zui's replay clears each dirty rectangle the same way.

The difference is in how a stale buffer catches up. zui replays the draw list over everything the
buffer missed ([`Pool.needs`](../../src/surface/shm.zig#L133-L141)). Chromium's Wayland software
path, [`WaylandCanvasSurface`](https://github.com/chromium/chromium/blob/70cd5c0c85b881165675295605d16399d9adfdca/ui/ozone/platform/wayland/gpu/wayland_canvas_surface.cc#L247-L277),
keeps up to three shm buffers and
[copies the missed region from the last painted buffer](https://github.com/chromium/chromium/blob/70cd5c0c85b881165675295605d16399d9adfdca/ui/ozone/platform/wayland/gpu/wayland_canvas_surface.cc#L115-L133),
then paints only this frame's damage. After painting it
[marks every other buffer stale there](https://github.com/chromium/chromium/blob/70cd5c0c85b881165675295605d16399d9adfdca/ui/ozone/platform/wayland/gpu/wayland_canvas_surface.cc#L313-L329).
A copy costs the same whatever the scene. A replay costs more with shadows, paths and text.

**Measured.** The probe built zui's real `draw.List`, `draw.Damage`, `draw.BufferAge` and
`draw.replay` as a package dependency. It used the canvas bench's scene: a 1920×1080 logical
background with 20 shadowed, bordered cards and a translucent badge on each. Two XRGB buffers
alternated, so each was two frames old. Times are pixel work only, in µs: the median of three run
medians of 1,000 frames after 100 warm-up frames, ReleaseSafe, one core.

| Scene | Repaint what was missed (zui) | Copy what was missed (Chromium) | Copy only what won't be repainted |
|---|---:|---:|---:|
| One card changes colour each frame, 1× | 139.3 | 128.0 | 120.3 |
| Same, 1.5× | 435.4 | 369.3 | 363.5 |
| A 2×20 px caret blinks, 1× | 2.2 | 2.2 | 2.6 |
| Same, 1.5× | 2.7 | 2.7 | 3.3 |
| Every card scrolls 3 px a frame, 1× | 728.0 | 968.6 | 753.3 |
| Same, 1.5× | 3,441.2 | 4,423.2 | 3,458.4 |

All 3,600 checked frames (200 per scene, scale and method) matched a fresh full replay byte for
byte. Copying everything missed, as Chromium does, is 33% slower while scrolling, because it copies
pixels that are about to be repainted. Subtracting this frame's damage row by row removes that loss.
That variant cuts paint time by 14% at 1× and 17% at 1.5× when one card changes. Scrolling
stays within the 5% noise threshold (+3.5% and +0.5%). A caret costs 0.4–0.6 µs more. The scene has no
text, which is where replay costs most, so the real gain may be larger (unmeasured). It is also
zero when the compositor releases a buffer at once and zui redraws the same one (Mutter, per the
[`buffers` option](../../src/surface/surface.zig#L96-L103)); then nothing is missed.

### Prioritising work off screen

cc ranks tiles [now, soon or eventually](https://github.com/chromium/chromium/blob/70cd5c0c85b881165675295605d16399d9adfdca/cc/tiles/tile_priority.h#L37-L61).
The ["skewport"](https://github.com/chromium/chromium/blob/70cd5c0c85b881165675295605d16399d9adfdca/cc/tiles/picture_layer_tiling_set.cc#L399-L446)
extends the visible rectangle by its recent motion, one second ahead for software raster
([settings](https://github.com/chromium/chromium/blob/70cd5c0c85b881165675295605d16399d9adfdca/cc/trees/layer_tree_settings.h#L99-L127)),
and a "soon" border adds 15% of the viewport, at most 312 px
([constants](https://github.com/chromium/chromium/blob/70cd5c0c85b881165675295605d16399d9adfdca/cc/tiles/picture_layer_tiling_set.cc#L40-L41)).

zui draws only what is visible and keeps no tiles, so raster prioritisation doesn't apply. The idea
does apply to work that is slow and can wait: decoding Tape thumbnails or Buzz previews. Order it by
distance from the viewport, in the direction of scrolling, and bound how far ahead it goes
(proposal, for the images milestone after M6).

## 3. Scrolling: latching, not leftovers

cc picks the scroll target once per gesture. [`FindNodeToLatch`](https://github.com/chromium/chromium/blob/70cd5c0c85b881165675295605d16399d9adfdca/cc/input/input_handler.cc#L2357-L2430)
walks up from the area under the pointer and latches to the first one that can move in the
direction of the gesture's first delta. It stops early at an area whose `overscroll-behavior`
forbids chaining. Every update then goes to
[that one area](https://github.com/chromium/chromium/blob/70cd5c0c85b881165675295605d16399d9adfdca/cc/input/input_handler.cc#L2211-L2260).
A new gesture of the same kind while a smooth scroll still runs
[re-latches to the area already moving](https://github.com/chromium/chromium/blob/70cd5c0c85b881165675295605d16399d9adfdca/cc/input/input_handler.cc#L171-L201).

Three tests pin this down, and each is a ready-made M4 test:

- [`ScrollChildBeyondLimit`](https://github.com/chromium/chromium/blob/70cd5c0c85b881165675295605d16399d9adfdca/cc/trees/layer_tree_host_impl_unittest.cc#L7107-L7155):
  a nested area scrolls to its limit and its parent doesn't move in the same gesture.
- [`ScrollAnimatedLatching`](https://github.com/chromium/chromium/blob/70cd5c0c85b881165675295605d16399d9adfdca/cc/trees/layer_tree_host_impl_unittest.cc#L10943-L11010):
  a wheel gesture over a child, started while the parent's smooth scroll is still running, stays
  with the parent until that animation ends.
- [`OverscrollBehaviorPreventsPropagation`](https://github.com/chromium/chromium/blob/70cd5c0c85b881165675295605d16399d9adfdca/cc/trees/layer_tree_host_impl_unittest.cc#L2716-L2760):
  containment stops chaining even at the first event.

A mouse wheel has no gesture phases, so the browser groups its events into one
[500 ms transaction](https://github.com/chromium/chromium/blob/70cd5c0c85b881165675295605d16399d9adfdca/content/browser/renderer_host/input/mouse_wheel_phase_handler.h#L18-L24).
The transaction ends early when the pointer moves more than 10 px, the modifiers change, or
[the main axis or direction changes while the first update went unused](https://github.com/chromium/chromium/blob/70cd5c0c85b881165675295605d16399d9adfdca/content/browser/renderer_host/input/mouse_wheel_phase_handler.cc#L224-L270).

This conflicts with two earlier zui notes. The [widget-core study](research-2026-12-09-widget-core.md#7-scroll-areas)
settled on passing "any residual at the clamp to the next eligible ancestor", and the
[Gio study](research-2026-12-19-gio.md#route-only-the-unused-part-of-a-scroll) found Gio splitting
each event that way. Chromium does that splitting only when choosing the target at the start of a
gesture. Mid-gesture leftovers are dropped, so a list scrolled to its end doesn't suddenly drag the
page. That matches the M4 gate "nested areas stop at their edges". **Proposal for M4:** latch per
gesture. A touchpad gesture runs until the pointer frame's axis stop; a wheel gesture uses the
500 ms, 10 px, modifier and direction rules. Choose the deepest area that can move at the gesture's
start. Keep the Gio study's ordering rules (apply queued deltas in order, choose one representation
per axis), which don't depend on this choice.

### A small CPU and Wayland design for M4

**Proposal.** It needs no layers, tiles or subsurfaces.

1. **Offset.** Keep each area's target offset in logical pixels, but apply it rounded to whole
   device pixels, so content moves rigidly and every row's edges snap the same way each frame. We
   didn't find where cc snaps scroll offsets, so this is zui's own rule (hypothesis on the cc side).
   Test at 1×, 1.25×, 1.5× and 2×: a row's device height must not change while it scrolls.
2. **Rows.** Build only visible rows (M4's plan). Give each row a key from the data, not from its
   place, so a scroll moves elements and damage stays automatic.
3. **Redraw.** Let the existing damage do the work: a scrolled viewport damages itself, and fixed
   elements outside it stay clean. Measured above: the 20-card scene redraws in 0.73 ms at 1× and
   3.4 ms at 1.5× while everything scrolls. Within budget at 144 Hz, but most of it.
4. **Stale buffers.** Use E2's copy with subtraction. While scrolling it neither helps nor hurts;
   it helps the frames around a scroll.
5. **Leave for later.** Shifting the old pixels by the scroll distance (a blit) instead of
   repainting. The widget-core study already named its conditions. Chromium's evidence doesn't
   change them.

**Failure modes to test.**

- **Alternating buffers.** A buffer two frames old misses two scroll steps, not one. Test 2, 3 and
  4 buffers with `expectFullRedraw`, including a resize during the scroll.
- **Clips.** Rows that cross the viewport's edge, nested clipped areas, and a focus ring that pokes
  out of a row. Paint bounds are cut to the clip ([damage.zig](../../src/draw/damage.zig#L282-L303)), so
  a row half hidden must still damage its visible half when it leaves.
- **Shadows and translucency.** A card shadow that crosses the viewport's edge, and a translucent
  sticky header over moving rows. Both are fine with repainting and break a naive blit.
- **Glass.** On an ARGB window with blur behind, the viewport background is see-through. A blit
  would move the window's own sheen with the content. Repainting doesn't.
- **Fractional scale.** A scroll of 1 logical px at 1.25× is 1.25 device px. Without step 1, rows
  shimmer by a pixel as rounding moves between them.
- **Memory.** Nothing here adds buffers. A copy reads the last shown buffer, which may be released
  only by `reclaim_hidden_ns`; then fall back to repainting.

## 4. Native widgets: focus, capture and text fields

### Capture and focus

On a press, views' [`RootView`](https://github.com/chromium/chromium/blob/70cd5c0c85b881165675295605d16399d9adfdca/ui/views/widget/root_view.cc#L517-L560)
walks up from the view under the pointer to the first that accepts it; that view gets the drags
and the release. If it is
[removed, the capture ends](https://github.com/chromium/chromium/blob/70cd5c0c85b881165675295605d16399d9adfdca/ui/views/widget/root_view.cc#L779-L800)
and no release is sent. zui does the same: a widget that disappears loses its press and its drag
([ui.zig](../../src/ui/ui.zig#L936-L960)).

Focus differs. When the focused view is removed, the focus manager
[clears focus](https://github.com/chromium/chromium/blob/70cd5c0c85b881165675295605d16399d9adfdca/ui/views/focus/focus_manager.cc#L585-L600).
zui moves it to [the next widget in build order](../../src/ui/ui.zig#L946-L950). For Buzz, deleting the
focused file row should leave the keyboard on the next row, so keep zui's rule and test it. views
also [restores the stored focus](https://github.com/chromium/chromium/blob/70cd5c0c85b881165675295605d16399d9adfdca/ui/views/focus/focus_manager.cc#L468-L486)
when a window becomes active again, if the view still exists. That is M5's "focus returned where it
was", and later the popup rule.

When focus moves into a scroll view, [`ScrollContentsRegionToBeVisible`](https://github.com/chromium/chromium/blob/70cd5c0c85b881165675295605d16399d9adfdca/ui/views/controls/scroll_view.cc#L1419-L1467)
does nothing if the target is visible. Otherwise it moves the least distance, and aligns the
leading edge of a target bigger than the viewport. This confirms the widget-core study's rule.

### Undo

[`TextfieldModel`](https://github.com/chromium/chromium/blob/70cd5c0c85b881165675295605d16399d9adfdca/ui/views/controls/textfield/textfield_model.cc#L55-L190)
merges edits by position, not by time or keys.

- An [insert](https://github.com/chromium/chromium/blob/70cd5c0c85b881165675295605d16399d9adfdca/ui/views/controls/textfield/textfield_model.cc#L208-L238)
  merges with the previous one if it starts where that one ended.
- A [replacement](https://github.com/chromium/chromium/blob/70cd5c0c85b881165675295605d16399d9adfdca/ui/views/controls/textfield/textfield_model.cc#L244-L287)
  of a selection absorbs typing that continues from its end.
- A [deletion](https://github.com/chromium/chromium/blob/70cd5c0c85b881165675295605d16399d9adfdca/ui/views/controls/textfield/textfield_model.cc#L289-L340)
  merges only with deletions in the same direction at the same place. Deleting a selection never
  merges.
- Undo seals the current edit. A [new edit clears redo](https://github.com/chromium/chromium/blob/70cd5c0c85b881165675295605d16399d9adfdca/ui/views/controls/textfield/textfield_model.cc#L1010-L1029).
  An IME composition records nothing until it is confirmed, and Backspace during one cancels it.

The history has no limit. M5 asks for bounded undo, so cap it by bytes and drop the oldest edits.
The tests to port as harness tests:
[`UndoRedo_BasicTest`](https://github.com/chromium/chromium/blob/70cd5c0c85b881165675295605d16399d9adfdca/ui/views/controls/textfield/textfield_model_unittest.cc#L1463-L1530)
(typing is one edit, backspaces are one edit),
[`UndoRedo_CursorTest`](https://github.com/chromium/chromium/blob/70cd5c0c85b881165675295605d16399d9adfdca/ui/views/controls/textfield/textfield_model_unittest.cc#L1800-L1818)
(moving away and back, then typing, still merges) and
[`UndoRedo_CompositionText`](https://github.com/chromium/chromium/blob/70cd5c0c85b881165675295605d16399d9adfdca/ui/views/controls/textfield/textfield_model_unittest.cc#L1939-L1975).

### Graphemes

Caret moves and Delete go by grapheme ([`IndexOfAdjacentGrapheme`](https://github.com/chromium/chromium/blob/70cd5c0c85b881165675295605d16399d9adfdca/ui/gfx/render_text.cc#L1294-L1330),
[`Delete`](https://github.com/chromium/chromium/blob/70cd5c0c85b881165675295605d16399d9adfdca/ui/views/controls/textfield/textfield_model.cc#L448-L478)).
Backspace on Linux, Windows and ChromeOS
[deletes one code point](https://github.com/chromium/chromium/blob/70cd5c0c85b881165675295605d16399d9adfdca/ui/views/style/platform_style.cc#L48-L55),
so a mistyped mark can be fixed without retyping its base letter. The test
[`EditString_ComplexScript`](https://github.com/chromium/chromium/blob/70cd5c0c85b881165675295605d16399d9adfdca/ui/views/controls/textfield/textfield_model_unittest.cc#L162-L203)
shows both on Devanagari: Delete removes "कि" whole; Backspace after "क्म्" removes only the
virama. zui has grapheme breaking ([unicode.zig](../../src/text/unicode.zig#L50)). Copy this rule for
M5 and port the test. zui draws no emoji yet. Once it does, check how this rule splits emoji
sequences, which this study didn't look at.

### IME, clipboard and passwords

Chromium's Wayland IME sends text-input-v3 surrounding text in
[a 4,000-byte window centred on the selection](https://github.com/chromium/chromium/blob/70cd5c0c85b881165675295605d16399d9adfdca/ui/ozone/platform/wayland/host/wayland_input_method_context.cc#L135-L191),
the protocol's limit. M5's field cap is 4,096 bytes, so once zui speaks text-input-v3 it must trim
the same way. A password field
[can't be copied or cut](https://github.com/chromium/chromium/blob/70cd5c0c85b881165675295605d16399d9adfdca/ui/views/controls/textfield/textfield.cc#L2075-L2126).
That matches the Rune follow-up's password notes.

## 5. Frame pacing and presentation

Viz draws [at once when every surface is ready](https://github.com/chromium/chromium/blob/70cd5c0c85b881165675295605d16399d9adfdca/components/viz/service/display/display_scheduler.cc#L731-L800),
waits for the late deadline when too many swaps are pending, and stops waiting for slow surfaces
while the user interacts. zui's runner draws as soon as a frame callback and a free buffer allow,
with one callback out at a time ([surface.zig](../../src/surface/surface.zig#L505-L512)), which is the
same back-pressure with fewer moving parts.

Chromium's Wayland [frame manager](https://github.com/chromium/chromium/blob/70cd5c0c85b881165675295605d16399d9adfdca/ui/ozone/platform/wayland/host/wayland_frame_manager.cc#L48-L70)
allows three frames in flight. It treats a frame callback 50 ms late as a freeze and 3 s late as
occlusion, to match Mutter's delay before `suspended`. zui calls a surface unseen after
[1 s](../../src/surface/surface.zig#L50). Both rules only stop drawing, so the difference is harmless,
but M3 should measure how long KWin takes to stop callbacks before tuning it. The frame manager also
[releases a buffer itself](https://github.com/chromium/chromium/blob/70cd5c0c85b881165675295605d16399d9adfdca/ui/ozone/platform/wayland/host/wayland_frame_manager.cc#L429-L440)
when Mutter destroys a role without sending `release`. If zui ever adds subsurfaces or popups that
come and go, test for that case.

## 6. Experiments

Each runs the §2 measuring protocol of [NEXT_PLAN](https://github.com/fakelozic/zui/blob/180c2ac/NEXT_PLAN.md), keeps the test floor, and is
dropped if it misses its gate.

**E1. An exact blend kernel with Skia's lane layout.** Rewrite `overWords` (and the coverage blends
built on `mul255Bytes`) with red/blue and green/alpha in 16-bit lanes.
*Reference test:* the probe's exhaustive loop as a unit test, against scalar `over`, on x86-64-v3,
baseline x86-64 and aarch64 (`-fqemu`). *Gates:* keep every golden unchanged. Time a list of
unscaled images with square corners, full draw opacity and translucent pixels. Require more than
5% less time outside the run spread on that workload. Check cards and partial redraws for
regressions, and measure span and mask changes separately. *Pitfalls:* wrapping
operations are safe only where the bound is proven (255 × 255 + 128 fits 16 bits); `maskRow`
leaves a pixel's alpha byte alone at zero coverage, and must keep doing so.

**E2. Copy the missed region forward.** In `Surface.begin`, copy what the chosen buffer missed
from the last shown buffer, minus this frame's damage, row by row, and replay only this frame's
damage. *Reference test:* `expectFullRedraw` on every frame with 2, 3 and 4 buffers, a resize mid
run, a scale change, `reclaim_hidden_ns` dropping the source (fall back to replay), and a failed
frame given up between `begin` and `present`. *Gates:* better than replay by more than 5% on a
scene with text, as well as the card scene; no change beyond 5% while scrolling; no allocation.
*Pitfall:* reading a buffer the compositor still holds is allowed for shm, but writing it is not.

**E3. Gesture latching in M4.** Build M4's routing around one latched area per gesture.
*Reference tests:* zui versions of `ScrollChildBeyondLimit`, `ScrollAnimatedLatching` and
`OverscrollBehaviorPreventsPropagation` through `ui.testing.Harness`, plus the wheel transaction's
timeout, 10 px slop, modifier change and direction change. *Gates:* M4's own. *Pitfall:* decide
the widget-core residual rule explicitly in the M4 change, and update that study's note.

**E4. Shadow tile misses.** Before changing the shadow key, replay a Buzz-like list of cards with
varying heights and count `ShadowTiles` misses per frame. Only if misses cost more than 5% of frame
time, try a size-free key. *Reference test:* tile path and direct path byte-identical for every
size from 1 px to the 128 KiB limit, at 1×, 1.25×, 1.5× and 2×. *Pitfall:* zui's blur is not
truncated, so "the middle is constant" must hold bit for bit, not only to the eye.

**E5. Undo and grapheme rules for M5.** Port the three undo tests and the Devanagari test.
*Gates:* M5's own, plus no allocation per keystroke with the history full, and the oldest edits
dropped first.

## 7. What not to take

- **Layers, property trees, render surfaces and commit threads.** They exist to let the GPU
  composite a web page while JavaScript runs. zui draws one list on one thread into one buffer.
- **Tiles, rastering ahead and GPU raster.** They trade memory for scroll smoothness at web scale.
  zui's budget is 2 × w × h × 4 bytes plus 2 MB per window.
- **Runtime CPU dispatch.** Not until a baseline-built package exists and its speed is measured.
- **Approximate division.** It breaks equal bytes on PC and phone, for about 10% in a microkernel.
- **Draw loopers, LCD text and display-list serialisation.** Nothing in zui's apps needs them.

## 8. How this was checked, and its limits

Upstream files were fetched at the pinned commits from the GitHub mirrors and read locally. Line
links were checked against those copies. Nothing of Chromium was built or run.

The rounding probe was a Zig 0.17.1 program that imported zui's [canvas.zig](../../src/draw/canvas.zig)
as a module and linked a C++ file. That file held Skia's `SkPMSrcOver_AVX2`, `SkPMSrcOver_SSE2`,
NEON kernels and scalar `SkPMSrcOver`, cut from the pinned sources by line range. It ran natively
(x86-64-v3) and as a static aarch64-musl binary under `qemu-aarch64`. The copy-forward probe was a
separate package that depended on zui by path. Both lived under the sibling `zui-stress` folder and
were deleted afterwards.

**Limits.** Timings are headless, from one PC, with no compositor or display. They are kernel and
replay times, not frame times. NEON results under qemu show correctness only; no phone timing was
taken. The copy-forward scene has no text, images or paths. The rounding census assumes an opaque
destination. A translucent destination's colour channels are a subset of the same cases, and its
alpha channel is the colour case with the source channel equal to the source alpha. Chromium's
choice of tile size and whether a given build enables partial raster weren't checked. Where cc snaps
scroll offsets wasn't found.
