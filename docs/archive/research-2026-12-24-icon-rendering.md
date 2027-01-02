# How to improve small interface icons in zui

24 December 2026 · Reviewed `main` at `66358b5` with Zig 0.17.1 · Research and proposals

**Keep the current canvas.** Start with a failing test for a one-pixel plus sign and a scale sweep
for a three-line menu. Both expose differences before colour blending. For consistent icons beside
text, give the artwork its own alignment and weight information. These changes can benefit CPU-only
system apps without requiring the GPU painter.

All 139 drawing tests passed at the reviewed revision. The two measurements below come from
separate headless CPU probes. The GPU path was read in source. There was no new GPU run or
pixel comparison against macOS. The proposed API and tests have not been added to zui.

## 1. Two cases to reproduce first

For both probes, clear a 40 × 40 ARGB8888 canvas to transparent black, set `Canvas.tone` to
`.plain`, and use opaque white ink. Draw at (0, 0) into a 16 × 16 logical rectangle with a
16 × 16 view box. Pass the SVG path data to [List.svg](../../src/draw/list.zig#L229), then pass
the recorded rectangle, view, points, contour ends and style to
[Canvas.symbol](../../src/draw/canvas.zig#L1002). Reset the list and clear the canvas between cases.
Read the high byte of each pixel. It gives coverage from 0 to 255, independent of display gamma.

### A. Crossing strokes lose ink and overlapping fills gain ink

At 100% scale (`per120 = 120`), set `sharp = 0`. Each row is **one path command**.
Read the four pixels where x and y are each 7 or 8. All four gave the same value in each case.

| Construction | SVG path data | Measured alpha per centre pixel |
|---|---|---:|
| Two open strokes, width 1 | `M3 8H13M8 3V13` | 128 (50%) |
| Two filled rectangles, same winding | `M2.5 7.5H13.5V8.5H2.5Z M7.5 2.5H8.5V13.5H7.5Z` | 255 (100%) |
| One filled outline | `M2.5 7.5H7.5V2.5H8.5V7.5H13.5V8.5H8.5V13.5H7.5V8.5H2.5Z` | 191 (75%) |

**Expected coverage is 75%.** Each bar covers half of each centre pixel. They share one quarter,
so their union covers ½ + ½ − ¼ = ¾. The stroke has round caps and the fills have square ends.
Compare just those four pixels because the shapes differ at the ends.

- [StrokeTile.add](../../src/draw/canvas.zig#L3399) keeps the nearest segment for each pixel.
  At the crossing it accounts for only one bar. The [slow reference](../../src/draw/canvas.zig#L1154)
  uses the same rule, so agreement between the two implementations cannot catch this error.
- [Canvas.fillTile](../../src/draw/canvas.zig#L1062) feeds both contours to one accumulator.
  [Raster.finish](../../src/draw/raster.zig#L263) takes the absolute signed sum and clamps it to one.
  The shared quarter contributes twice. A maximum of the two individual alpha values would also
  be wrong here, giving only half coverage.

**First experiment.** For static monochrome symbols, expand strokes with the intended caps and
joins and compute the union of same-paint shapes during asset preparation. Store the resulting
outlines. Preserve holes, winding and intentionally separate translucent or differently coloured
layers. This provides an immediate option for prepared assets. General runtime paths still need
their own solution if they must reproduce the same coverage.

**Test before changing shared code.** Aim for 191 ± 1 in each centre pixel. Add translated
crossings, a diagonal X, a T junction, a hole and a ring meeting a handle. Compare against a
high-resolution reference that tests the union at each sample before averaging. The rasteriser
also draws letters, so run text goldens before changing its fill rule or accumulation.

### B. Full sharpening can double the stroke width in one scale step

Use `M3 4H13M3 8H13M3 12H13` with a stroke width of 1.17 logical pixels, as used for the
[sharpness example](../../src/draw/tests.zig#L635). At each scale, read a vertical column through
the middle of the three bars, far from the caps. Divide the sum of the alpha bytes by 255 and
then by three. This measures mean covered width in device pixels, not perceived brightness.

| Scale in 120ths | Display scale | Requested width | Sharp 0 | Sharp 0.5 | Sharp 1 |
|---:|---:|---:|---:|---:|---:|
| 120 | 100% | 1.170 | 1.169 | 1.173 | 1 |
| 150 | 125% | 1.463 | 1.459 | 1.463 | 1 |
| 153 | 127.50% | 1.492 | 1.493 | 1.494 | 1 |
| 154 | 128.33% | 1.502 | 1.498 | 1.498 | 2 |
| 180 | 150% | 1.755 | 1.757 | 1.757 | 2 |
| 210 | 175% | 2.048 | 2.047 | 2.047 | 2 |
| 240 | 200% | 2.340 | 2.337 | 2.337 | 2 |

This is an intentional trade-off in [PathStyle.sharp](../../src/draw/canvas.zig#L202).
[wholeWidth](../../src/draw/canvas.zig#L3067) rounds to the nearest whole pixel, with a minimum
of one. At 153/120 and 154/120 the requested widths straddle 1.5. The fully sharpened stroke
jumps from one to two pixels. The default for general paths is **0**.

**First experiment.** Try the existing `sharp = 0.5` for stationary interface symbols. It fits
features to the grid while keeping the requested width. Keep 0 for motion and retain 1 for
artwork that deliberately needs whole-pixel strokes. At 0.5 the [grid](../../src/draw/canvas.zig#L3102)
still chooses centres according to rounded width, so check for a half-pixel shift as well as weight
changes. A new mode is worth considering only if those checks show a visible problem.

**Proposed test.** Sweep every scale step from 120 through 240 and several fractional origins.
For this menu at 0.5, check that mean width tracks the target within 0.02 device pixels. Also check
equal bar spacing, symmetry, open gaps and position when motion stops. The existing
[sharp-symbol test](../../src/draw/canvas.zig#L5245) deliberately verifies whole widths at 1.
Keep that contract.

## 2. What the renderer already does well

| Stage | Current behaviour | Implication |
|---|---|---|
| Geometry | [Pen](../../src/draw/pen.zig#L30) adapts curve subdivision to the requested logical size, targeting 0.01 logical pixels. [List.path](../../src/draw/list.zig#L242) accepts straight contours. | Keep original curves available when size changes. Increasing subdivision alone cannot fix the crossing. |
| Grid fitting | [Mapping.sharpened](../../src/draw/canvas.zig#L3003) finds straight features and flat curve extrema and moves the intervening geometry with them. | Build on this for static symbols. Check circles, tight gaps and diagonals separately. |
| Blending | [Tone and Ink](../../src/draw/canvas.zig#L324) adjust edges according to ink and background. Defaults are 0.3 for light ink and 0 for dark ink. | Test both polarities after verifying the raw mask. Changing tone cannot recover missing coverage. |
| CPU redraw | [Replay](../../src/draw/replay.zig#L292) calls the canvas for paths that need repainting. | Unchanged areas already benefit from damage tracking. Measure repeated rasterisation before adding a cache. |
| GPU redraw | [Maker.symbol](../../src/gpu/maker.zig#L489) uses the CPU canvas to produce separate one-byte fill and stroke masks, then reuses them across colours. | Geometry fixes can reach both painters. Check the final composite separately because the GPU estimates the colour underneath. |
| Bitmap app icons | [Fitted and resize](../../src/draw/resize.zig) resize and retain images. [Smaller](../../src/draw/smaller.zig) handles repeated downscaling. | Use a matching theme asset when available. Keep full-colour app artwork separate from the monochrome symbol work. |

## 3. What Apple documents and what zui could adopt

Apple's strongest transferable idea is to design symbols alongside type. The system can choose
a drawing, adjust its weight and align it with a label before any pixels are painted.

| Apple practice | What it suggests for zui |
|---|---|
| [SF Symbols](https://developer.apple.com/sf-symbols/) has nine weights and three relative scales. [Apple's design talk](https://developer.apple.com/videos/play/wwdc2021/10097/) explains how stroke weight stays matched to type when scale changes. | Separate emphasis relative to a label from display density. A larger backing buffer alone should not select a bolder drawing. |
| [Custom symbols](https://developer.apple.com/documentation/technologyoverviews/creating-custom-sf-symbols) can interpolate compatible closed outlines from three small-scale sources, Ultralight, Regular and Black. Hand-drawn variants can override the result. | Start with a few authored variants. Add interpolation only where paths and control points correspond and the intermediate drawings look good. |
| [Apple's icon guidance](https://developer.apple.com/design/human-interface-guidelines/icons) shows a taller alarm clock and extra padding under a bottom-heavy download arrow. [SF Symbols alignment](https://developer.apple.com/videos/play/wwdc2019/206/) uses margins and the capital-letter height. | Store optical offsets, side margins and baseline information. Align a row of symbols and labels using those metrics. |
| [Hierarchical rendering](https://developer.apple.com/videos/play/wwdc2021/10097/) assigns different emphasis to parts of one symbol. | Allow optional layers, for example a strong download arrow over a lighter cloud. Keep a single-colour fallback. |
| [macOS image guidance](https://developer.apple.com/design/human-interface-guidelines/images) covers 1× and 2× assets. [Icon Composer](https://developer.apple.com/icon-composer/) separately handles layered app icons. | Judge results at 1× and fractional scales as well as 2×. A 16-point icon at 2× has four times the pixel area of one at 1×. |

Apple's three symbol scales are relative to text. The small-size artwork proposed below is a
separate zui design choice. The sources above do not establish Apple's exact anti-aliasing,
runtime hinting, gamma adjustment, caching or CPU/GPU split. No claim about those internals is
needed for these recommendations.

## 4. A small optional symbol layer

Today the [path record](../../src/draw/list.zig#L83) describes geometry and paint. The
[motion example](../../examples/motion/main.zig#L144) positions an icon and its label by hand.
[Text layout](../../src/text/layout.zig#L114) exposes line height and ascent. Ascent alone does
not tell us where a capital letter ends.

**Proposed design.** Keep the existing path API. Let a symbol helper select artwork, lay it out
and emit ordinary draw commands. Start with a small set of original icons.

- **Artwork.** Keep a view box, closed outlines, optional component layers and a stable revision.
  For small icons, simplify detail and open narrow gaps. Check the silhouette at actual size.
- **Metrics.** Record a baseline, left and right margins and optical offsets. Use cap height where
  available and define a fallback for fonts without it. Keep button hit targets independent of ink bounds.
- **Variants.** Try Light, Regular and Bold with Small, Regular and Large artwork where needed.
  Let a missing variant fall back to the nearest suitable drawing. A full set of nine drawings
  per icon is unnecessary for the experiment.
- **Caller choices.** A search symbol beside a label could request size 16, regular weight,
  text alignment and the label's colour. Resolve these choices into geometry before rasterisation.
  Preserve the precise fractional position during motion.

A useful first set is plus, close, menu, search, settings, heart, bell, Wi-Fi, eye and trash.
Together they exercise crossings, diagonals, spacing, rings, optical centring and small internal gaps.

## 5. Performance and verification

**CPU cache proposal.** Benchmark repeated redraws before reserving memory. A single alpha plane
for 100 tightly packed 16 × 16, 24 × 24 or 32 × 32 masks costs 25, 56.25 or 100 KiB respectively.
Padding, extra layers and metadata add to those figures. If reuse pays off, try a lazily allocated
64–128 KiB cache with eviction and a direct drawing fallback.

Key a mask by geometry revision, selected variant, physical dimensions, scale, stroke style,
sharpness, layer and any fractional position that affects coverage. Apply colour and tone at draw
time. Verify that recolouring reuses the mask and that changing geometry invalidates it. Compare
cold and warm redraw time, peak memory and allocations for scrolling, hovering and an idle window.
Keep the CPU-only path usable with no cache or GPU dependency.

| Order | Work | Evidence to collect |
|---|---|---|
| 1 | Add the crossing and scale probes to the drawing tests. | Record the current numbers before changing the implementation. Keep the geometric reference independent. |
| 2 | Compare prepared outlines and the existing 0.5 setting with current icons. | Check 12, 16, 20, 24 and 32 logical pixels at 100%, 125%, 150%, 175% and 200%, plus the 153/154 boundary. |
| 3 | Prototype optical metrics beside real text. | Compare light and dark themes, normal and bold labels, stationary and moving symbols, and full versus clipped redraws. |
| 4 | Review new goldens and check both painters. | Extend [icon and sharpness scenes](../../src/draw/tests.zig#L627), retain existing text tests, and verify [GPU mask reuse](../../src/gpu/maker_tests.zig#L169) and final colour output. |
| 5 | Consider caching, interpolation and hierarchical layers independently. | Keep each change only when measurements or visual review justify the cost. |

**First decision after testing.** If prepared outlines and the current half-sharp setting solve
the visible problems for the sample set, ship those through the optional symbol layer first.
Use any remaining failures to decide which general canvas changes are worth their cost.
