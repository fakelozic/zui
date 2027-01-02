# Shadows in zui — rendering review and repair plan

24 December 2026 · [Reviewed revision 66358b5](https://github.com/fakelozic/zui/tree/66358b5900c94265227ce8c5dd831bac46d2dcf87c575d283bd03908281c9567) · Zig 0.17.1

**Fix the edge of a moving translucent box first.** Its own shadow can darken a whole row inside
the box for one frame. The CPU and GPU agree on the wrong pixel. A second issue leaves a fringe
even when the shadow has no offset, blur or spread. Both have small, deterministic test cases below.

Keep the existing Gaussian renderer. Its main opportunity for speed is reusing broad shadows at
high display scales. For visual design, start with the primary button's press and a floating menu.
They need different depth cues. Keep system apps on the CPU and avoid a new per-window allocation.

## Work that can be split up

| Order | Area | First deliverable |
|---|---|---|
| 1 | [Moving and coincident edges](#1-moving-and-coincident-edges) | Turn the measured pixels into regression tests. Fix the shared geometry and the GPU representation together. |
| 2 | [Spread and blur](#2-spread-and-blur) | Preserve square corners under positive spread. Document the small-blur threshold. |
| 3 | [Cache](#3-when-a-shadow-stops-fitting-the-cache) | Reproduce the 2× miss. Try a few larger slots within the same byte budget. Coordinate the key with item 1. |
| 4 | [Controls and colour](#4-what-the-controls-actually-draw) | Compare a pressed button and a two-layer popup in both themes, using the existing drawing API first. |
| 5 | [Window and verification](#5-window-shadows-and-verification) | Test the margin, animated clips, removal and painter agreement. |

**Evidence.** The measurements used an isolated copy of the revision above. All 139 drawing tests
and all 10 existing offscreen card tests passed on the baseline. All five additional CPU probes
produced identical output on `f69cb6e`, the revision used for the relative source links. The extra
probes and alternative cache layout lived outside the repository. Results below are observations on an i5-12400F and RTX 3060. Suggested changes, acceptance
targets and proposed styles have not shipped. Use the linked function names if line numbers move.

## How a shadow reaches the screen

- [List.box](../../src/draw/list.zig#L196) records one optional [outer shadow](../../src/draw/canvas.zig#L223)
  per box. Offsets, spread and blur are logical pixels. Colour includes opacity. There is no built-in
  elevation scale, inset shadow or arbitrary path shadow in this command.
- [paintBounds](../../src/draw/list.zig#L378) includes the shadow's spill. [shadowBounds](../../src/draw/canvas.zig#L876)
  expands the displaced rectangle by spread plus three Gaussian standard deviations, then adds a
  device-pixel guard. Damage tracking can clear the old footprint after removal.
- [Replay](../../src/draw/replay.zig#L278) paints the shadow behind the fill and border. The CPU
  [blur calculation](../../src/draw/canvas.zig#L2401) uses σ = blur × display scale / 2, integrates
  horizontal intervals with an error function, and takes six vertical samples around curved corners.
  Straight regions have a cheaper path. This is related to [Evan Wallace's rounded shadow method](https://madebyevan.com/shaders/fast-rounded-rectangle-shadows/).
- [ShadowTiles](../../src/draw/canvas.zig#L2635) stores one byte of coverage per retained sample.
  Flat middle rows and columns repeat. Colour and background can change without rebuilding the mask.
  [coverRow](../../src/draw/canvas.zig#L1871) blends premultiplied colour in encoded channel values.
  The text and edge tone settings do not adjust the whole shadow.
- [GPU Maker](../../src/gpu/maker.zig#L261) sends geometry and sigma. Large interiors can be skipped
  using four strips. The [vertex shader](../../src/gpu/shape.vert#L24) expands the draw area and the
  [fragment shader](../../src/gpu/shape.frag#L125) evaluates the shadow directly. The CPU tile cache
  does not accelerate this shader.

## 1. Moving and coincident edges

### A. A translucent panel shows its own shadow while gliding

**Reproduce.** Use a 192 × 192 ARGB8888 canvas cleared to transparent, scale 1, and a single
stable element ID. Draw a 64 × 40 box at x = 32 with radius 10, exponent 2, white fill at 50%
opacity and no border. Use a black shadow at 35%, dy = 4, blur = 12, dx = spread = 0.
Reset the list each frame, keep the same [Glide](../../src/draw/glide.zig#L65), call its
`mark` before `replayAll`, and read the premultiplied pixel at (64, 71).

| Frame | Logical y | Animating | Box marked moving | Pixel AARRGGBB |
|---|---:|---|---|---|
| Establish previous position | 32.25 | yes | no | `80808080` |
| Arrive | 32 | yes | yes | `A2808080` |
| Rest | 32 | no | no | `80808080` |

The last two frames have **identical geometry**. The alpha rises from 128 to 162 during movement
while RGB stays 128. Over white this produces a grey line inside a white panel. A fully transparent
fill makes the leak easier to see. At 1× the same pixel goes from alpha 0 to 69. With the 50% fill,
the difference was 34 alpha steps at 1×, 1.25×, 1.5× and 2×, sampled one device row above the
bottom at the horizontal centre. The GPU matched the 1× sample exactly. Across the two complete
1× glass images, the largest CPU/GPU channel difference was one.

**Cause.** [boxBetween](../../src/draw/canvas.zig#L523) moves the fill continuously but calls
[shadowAround](../../src/draw/canvas.zig#L925) with `under = 1`. It shrinks the snapped cutout by
one device pixel to prevent a bright seam at an antialiased edge. That workaround becomes visible
through a translucent surface. [GPU Maker](../../src/gpu/maker.zig#L269) repeats it. The shadow centre
itself already uses fractional coordinates. The [drawing guide](../concepts/drawing.md#shadows) should
distinguish the moving fill, the displaced shadow and the snapped cutout.

**Suggested repair.** Define the cutout from the same silhouette used by the fill. For moving
boxes use the actual fractional shape. Keep shadow coverage zero at fully covered interior pixels
regardless of fill opacity. At a partial edge, account for shape coverage once. Compare a combined
edge composite against a supersampled reference before removing the old overlap guard. Simply
setting `under = 0` everywhere risks bringing back the seam. Keep the fast opaque interior skip.

On the GPU, inspect [Shape.own](../../src/gpu/shape.zig#L38), the integer edges written by Maker and the
[shader cutout](../../src/gpu/shape.frag#L173). Fractional owner edges may need a different representation.
If the representation changes, update validation and the shader together. Keep the no-shadow and
stationary fast paths cheap.

**Acceptance.** The last two frames should have identical fully covered interior pixels. Check
quarter-pixel motion in both axes and both directions over black, white, checkerboard and transparent
backgrounds. Test fill alpha 0, 0.5 and 1 with and without a border. Look for an inner rim or a
bright gap outside. Extend [the moving GPU scene](../../tests/card.zig#L164), which currently uses
opaque moving cards. Comparing painters alone misses a defect they share.

### B. An undisplaced hard shadow can leave a fringe

**Reproduce.** Use the same canvas and rectangle, draw only `Canvas.shadow` with opaque black,
and set dx, dy, spread and blur to zero. Each case begins on a clear canvas. The caster and
cutout coincide, so a geometrically clipped outer shadow should contribute no pixels.

| Geometry | Nonzero pixels on CPU | Highest alpha out of 255 |
|---|---:|---:|
| Square, y = 32 | 0 | 0 |
| Square, y = 32.25 | 64 | 64 |
| Square, y = 32.49 | 64 | 125 |
| Radius 10, exponent 2, y = 32 | 68 | 62 |
| Radius 10, exponent 5, y = 32 | 60 | 63 |

The GPU reproduced the 32.25 square and the exponent-2 rounded case with a transparent box.
For a moving transparent box with radius 10 at y = 32, both painters gave **255** at (64, 71)
even with all four geometric shadow parameters zero.

There are two causes. [shadowShapes](../../src/draw/canvas.zig#L889) uses snapped owner edges
and unsnapped caster coordinates. At a coincident rounded boundary,
[Blurred.beside](../../src/draw/canvas.zig#L2488) multiplies caster coverage by one minus owner
coverage. For identical fractional coverage c this leaves c × (1 − c), up to one quarter.
Clipping two identical silhouettes before averaging would leave zero.

**Suggested repair.** Skip a true zero-offset, zero-spread, zero-blur outer shadow before cache
lookup and before GPU emission. Suppress the corresponding [GPU ground estimate](../../src/gpu/maker.zig#L215)
too. Preserve displaced hard shadows. For general hard shadows test the area of the caster outside
the owner at shared sample positions, including partially overlapping edges. Verify the zero case
again at fractional scales and with nonzero radii. A zero-only shortcut does not fix case A.

## 2. Spread and blur

**Square corners become round.** At (32, 32), 64 × 40, radius 0, exponent 2, spread 6, zero
offset and blur, opaque black on clear, both painters return alpha 0 at (26, 26). A square
expansion would cover the whole pixel. Both currently add spread directly to the radius.

If the intended contract is [CSS outer shadow geometry](https://www.w3.org/TR/css-backgrounds-3/#shadow-shape),
preserve zero radius. For a positive spread s larger than radius r, the Level 3 correction adds
`s × (1 + (r/s − 1)³)` to r. Otherwise use the ordinary adjustment and clamp to the available
half-size. Share this calculation between [CPU](../../src/draw/canvas.zig#L899) and
[GPU setup](../../src/gpu/maker.zig#L277). Treat the extension to superellipses as a design choice.
Test radii 0, 1, 5, 6 and 10 against spread 6, negative spread, and complete collapse.

**Small blur has a discontinuity.** Both renderers switch from geometric coverage to Gaussian
point sampling at σ = 0.25 device pixels. In the square y = 32.25 case above, alpha at (64, 72)
went from 64 at blur 0.49 to 40 at 0.50 at 1×. If blur animates through this region, compare
against a pixel-integrated Gaussian. Correct caster alignment first, then see how much remains.

**The six-sample approximation is a lower priority.** I compared a 40 × 40 box at (76, 76),
radius 20, on the same canvas with opaque black, zero offset and spread. Blurs were 2, 3, 8, 16,
32 and 48. For all 12 combinations of blur and exponent (2 or 5), the cached and uncached CPU
images matched byte for byte.

An independent numerical reference integrated the full Gaussian horizontally with double-precision
erf and vertically with 8,192 midpoint slices over the shape. For each vertical coordinate y relative
to the centre, the half-width was `20 × (1 − |y/20|^e)^(1/e)`. I compared pixel centres in the
lower-right quadrant outside the bounding square, keeping the cutout out of this test. Doubling
from 4,096 slices changed those reference values by at most 0.07 alpha steps. Maximum error was
3.78/255 for circular corners and 6.75/255 for exponent 5. This is a limited sample of point values,
not a bound on all shapes or a test of the entire pixel footprint. Keep the existing method until
a visible case warrants more samples. Use a transpose test to catch directional bias.

## 3. When a shadow stops fitting the cache

**Measured.** One 360 × 240 logical panel at (128, 128), radius 14, exponent 5, dx = 0, dy = 8,
spread 0, black at 18%, on a 1280 × 960 XRGB8888 canvas. Zig 0.17.1 ReleaseFast, one CPU thread.
Warm the mask once and time 100 consecutive `Canvas.shadow` calls per batch. Take the median of
five batches, alternating cache enabled and disabled. These are microseconds per shadow call.
The benchmark reused the destination without clearing. It excludes panel fill, layout and presentation.

| Scale | Blur | Current cache | Current time | Cache off | Temporary 16 × 256 KiB trial |
|---|---:|---|---:|---:|---:|
| 1× | 24 | hit | 27 µs | 237 µs | 28 µs |
| 1.5× | 24 | hit | 59 µs | 465 µs | 73 µs |
| 1.5× | 32 | miss | 637 µs | 649 µs | 103 µs |
| 2× | 16 | hit | 75 µs | 519 µs | 73 µs |
| 2× | 24 | miss | 818 µs | 797 µs | 128 µs |
| 2× | 32 | miss | 1,116 µs | 1,110 µs | 1,261 µs, still a miss |

[The current cache](../../src/draw/canvas.zig#L2643) has 32 slots of 128 KiB. Even after compressing
the repeated middle rows and columns, [get](../../src/draw/canvas.zig#L2725) declines a mask larger
than one slot. The direct fallback is correct. The [drawing guide](../concepts/drawing.md#shadows)
should distinguish bounded work per sample from total work across a wider shadow and cache misses.

The temporary trial changed only slot count and capacity in a separate build. Both configurations
reserve 4 MiB of mask storage. Resident memory was not measured. A larger slot helped two cases
and still missed the largest one. Timing varied between runs. **Do not halve the entry count based
on a one-panel benchmark.** Fractional positions can need many slots for the same size.

**Next experiment.** Try 24 × 128 KiB plus 4 × 256 KiB within the same budget, or pool the
existing storage. Count hits, capacity misses, small-clip bypasses, evictions and bytes touched.
Compare a single popup with a scrolling grid at 4/3 scale, repeated resizing and two-layer shadows.
Measure cold time, warm time, p95 and resident memory. Keep direct drawing on contention. An idle
window with no damage should not redraw just to populate the cache.

**Related fix.** [canBand](../../src/draw/replay.zig#L201) queries
[shadowCached](../../src/draw/canvas.zig#L908) with the stationary cutout. A moving box currently
paints with a different key. Build the query and paint key from the same geometry. This overlaps
finding D-15 in the 24 December review. Coordinate with the moving-edge fix before changing the key.

## 4. What the controls actually draw

| Component | Current behaviour | Suggested experiment |
|---|---|---|
| [Primary button](../../src/ui/button.zig#L191) | dy 1, blur 3, spread 0. Press halves alpha. Geometry stays fixed despite the comment saying it tightens. Disabled buttons lose the shadow. | Compare the current fade with dy 1 → 0.5 and blur 3 → 2 on press. Keep immediate press feedback, reduced motion and the keyboard ring. Measure cache churn during release. |
| [Theme](../../src/ui/theme.zig#L118) | Dark primary uses black at 35%. Light primary uses #1B1E24 at 18%. Normal and plain have no default shadow. | Retain the existing quiet default for ordinary controls. In dark mode judge fill and edge contrast alongside the shadow. |
| [Toggle](../../src/ui/toggle.zig#L222) | An enabled knob casts black at 25%, dy 1, blur 2 on either theme. | Compare on and off tracks in both themes. Expose a theme override if the fixed colour proves inadequate. |
| Floating menu or dialog | Callers choose their own box geometry and shadow. | Prototype two layers through existing draw commands before adding public fields. |

**Measured colour.** On each theme's own background, draw a 96 × 36 button's shadow at (32, 32),
radius 8, exponent 5, scale 1. At (80, 68), the first pixel below it, the light background #F4F5F7
became #DBDCDF at rest and #E7E9EA pressed. The dark background #1B1E24 became #15171C and
#181B20. These are composited pixel values, not usability scores. They show why matching opacity
across themes would be a poor target. Do not change the entire renderer's colour space to tune one
control. Retune opacity if the blending space changes.

**Design trial, not a new default.** For a light-theme popup, draw an empty box with the popup's
radius and exponent and a broad shadow (dy 10, blur 24, spread −5, neutral black 17%). Then draw
the actual panel once with a short shadow (dy 1, blur 3, spread 0, black 9%). Keep both in the
same damage group. For dark mode, try a lighter panel and a fine contrasting edge first. Compare
with one shadow and with no shadow. Test transparent boxes after the motion fix. Avoid applying
this two-layer treatment to every card.

The reasoning comes from [research on depth from shadow offset](https://doi.org/10.1167/jov.21.12.15),
[Fluent's separation of directional and ambient cues](https://fluent2.microsoft.design/elevation/)
and [Material 3 tonal elevation](https://developer.android.com/develop/ui/compose/designsystems/material3).
The specific numbers above are starting points for visual review. Judge them at actual size on
light, dark, coloured and busy backgrounds. The focus indicator should remain clear with shadows off.

## 5. Window shadows and verification

[Chrome](../../src/surface/chrome.zig#L45) deliberately uses an outline and no shadow margin.
[Toplevel.marginNow](../../src/surface/toplevel.zig#L438) separately supports client-drawn shadows
on floating windows. Respect compositor decorations. Avoid double shadows, and keep maximised,
tiled and fullscreen windows free of shadow margins. See [window geometry](../concepts/surfaces.md#the-window-and-its-shadow).

For an optional client frame, derive the union of the shadow bounds relative to the visible window,
round each margin outward and include the device-pixel guard. Verify input regions, resizing,
corner cuts and partial redraws before combining the two paths. A larger ARGB surface consumes
extra memory in every buffer. Estimate that cost as four bytes times the extra device pixels
times buffer count, plus any stride padding.

### Verification checklist

- Add the section 1 fixtures to [canvas tests](../../src/draw/canvas.zig#L4030) and exercise the
  three-frame sequence through Glide and replay. Assert expected pixel values separately from
  CPU/GPU agreement. Run `zig build test` and, with a supported GPU, `zig build test-card`.
- Compare full and dirty redraws at 100%, 125%, 133⅓%, 150%, 175% and 200%. Move, resize,
  recolour and remove the panel. Check old and new bounds. In the probe, 30 combinations of
  five scales (excluding 133⅓%), spread −3/0/3 and moving/stationary matched full replay in
  seven-device-row clips at fractional origin (32.25, 32.25). This did not exercise every
  compositor or threaded strip path.
- Extend [shadow goldens](../../src/draw/tests.zig#L595) with translucent moving panels, a true
  zero shadow, small-radius positive spread and dark/light controls. Inspect changed pixels
  before accepting new images. Existing shadow goldens cover 1×, 1.5× and 2×.
- Keep [card comparison tolerances](../../tests/card.zig#L197). The extra offscreen probe compared
  six 1× scenes on one NVIDIA card. No AMD, Intel, live desktop or user-perception tests were run.
- Run `zig build docsnip-check docs` after updating the guide. Keep geometry fixes, cache
  experiments and visual defaults in separate reviews so regressions can be attributed.
