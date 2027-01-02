# Contrast in ZUI

24 December 2026 · Reviewed at `a3f88416b943`, rechecked at `4b1209c924c9` · Zig 0.17.1 · Linux, CPU renderer

**Keep both base palettes. Fix the places where a control changes what sits beneath its text,
where a state depends on colour alone, and where clipping can hide focus.** The default reading
colours have ample contrast. Making everything brighter in dark mode or darker in light mode
would miss the most serious problems.

## Work to split between contributors

| Order | Owner | First regression test |
|---|---|---|
| 1 | [Keyboard focus](#1-keyboard-focus-can-disappear) | Tab to a 64 × 36 button in a 64 × 36 window. Focus currently changes zero pixels. |
| 1 | [Segmented control](#2-segmented-control) | In light mode, click from Left to Bottom. At 32 ms both labels lose contrast across their strokes. In dark mode, check the selected shape against its track. |
| 1 | [Toggle](#3-toggle) | During a light-mode slide the knob and track reach 1.016∶1. Check the entire transition. |
| 2 | [Glass](#4-glass-and-blur) | The current 88% dark glass example with a standard plain button would put the pressed label at 3.415∶1 over white. |
| 2 | [Glow](#5-glow-and-layered-rows) | Check hover and selected rows on cards and menus in addition to the window. |
| 3 | [Drawing and theme support](#6-drawing-and-theme-support) | Check full-strength edges after 8-bit rounding, then add an opt-in higher-contrast style and a reliable path for theme changes. |

### Evidence and limits

I ran `zig build test-ui test-draw test-run test-surface test-dbus test-text --summary all` on an
isolated archive of each revision. **826 tests passed on the newer revision**, up from 824 on
the original. Seven extra temporary Zig probes yielded identical measurements on both revisions.
Source links refer to the newer revision. I also tried two changes in the first copy to isolate
the animation causes. Only this document was added to the repository. Each section gives
a fixture and an acceptance check to keep.

There are three kinds of evidence here. The focus and animation cases use actual headless
frames. The palette and layering cases use ZUI's colours, state functions and 8-bit source-over
compositing. The glass cases simulate an external backdrop. No real compositor screenshot, GPU
comparison, user study or accessibility certification is implied.

Use WCAG 2.2 as an engineering reference for this desktop toolkit. Aim for
[4.5∶1 for ordinary text](https://www.w3.org/WAI/WCAG22/Understanding/contrast-minimum.html)
and [3∶1 for essential non-text cues against their neighbours](https://www.w3.org/WAI/WCAG22/Understanding/non-text-contrast.html).
Check the unrounded ratio. A hover fill need not differ from its resting fill by 3∶1. The text
and required cues must still be identifiable in each state. Decorative edges and inactive controls
have different requirements. Checking animation frames is an additional quality target here.

## What already works

[ui.Theme](../../src/ui/theme.zig#L118) supplies separate dark and light palettes. Standard headings
and labels use the same foreground with different sizes and weights. The default is 20 px bold
for headings and 14 px medium for labels and buttons. [Ui.beginFrame](../../src/ui/ui.zig#L975)
picks the nearest available faces. A separate `dim` colour is available for supporting information.

| Opaque window, contrast to 1 | Dark | Light |
|---|---:|---:|
| Main text against background | 15.038 | 15.305 |
| Dim text against background | 8.783 | 7.175 |
| Focus colour against background | 7.993 | 6.143 |
| Off-track border against background | 3.454 | 3.137 |
| Primary button label, minimum sampled | 4.805 | 5.169 |
| Normal button label, minimum sampled | 8.411 | 13.635 |
| Plain button label, minimum sampled | 5.300 | 4.827 |

For the last three rows I called [button.look](../../src/ui/button.zig#L172) with hover and press
each at 0 to 1 in steps of 0.01. That gives 10,201 combinations per kind per theme, including
combinations normal input may never reach. I composited the fill onto the window with
[Canvas.blendAt](../../src/draw/canvas.zig#L540) and compared the label with the resulting colour.
All enabled buttons passed on those backgrounds. Keep [the endpoint tests](../../src/ui/theme.zig#L200)
and add the missing cases below.

The normal button's border against the window measures only 1.604∶1 dark and 1.298∶1 light.
That can be a useful quiet edge when the label and context identify the action. A field whose
outline is the only way to discover it needs a stronger edge. Preserve hierarchy with spacing,
grouping, size and weight before reducing text contrast.

Disabled primary labels are worth a separate design decision. Their contrast on the faded fill
is 2.824∶1 dark and 1.546∶1 light. Inactive controls are exempt from the ordinary text minimum,
but users still benefit from knowing which action is unavailable. Try a neutral disabled fill
with a legible label, particularly in light mode. Put any reason for the disabled state in
ordinary supporting text.

## 1. Keyboard focus can disappear

**Measured.** Put one normal “OK” button in a column with zero padding, dark theme, motion off.
Use [ui.testing.Harness](../../src/ui/testing.zig#L158), settle, copy the pixels, tap Tab and settle
again. Assert the button owns focus and `focus_visible` is true. Compare the two buffers.
Repeat with padding on all sides and grow both dimensions by twice that padding.

| Padding | Window | Changed device pixels at 1× | Pixels changing by at least 3∶1 |
|---|---|---:|---:|
| 0 | 64 × 36 | 0 | 0 |
| 2 | 68 × 40 | 52 | 12 |
| 4 | 72 × 44 | 488 | 436 |

At zero padding, 1.25×, 1.5× and 2× also changed **zero pixels**. The control takes focus.
The [button painter](../../src/ui/button.zig#L227) places the entire 2 px ring outside a 2 px gap.
The surface clips it away. The [switch painter](../../src/ui/toggle.zig#L228) uses the same geometry.
The [segmented painter](../../src/ui/segmented.zig#L426) draws inside its slice.

**Repair.** Reserve the required space where layout permits. When the visible clip cannot contain
the outer ring, use an inset or two-tone indicator that stays within the visible control. Check
the ink against the actual fill, especially blue primary buttons. Preserve the hit rectangle.
Never draw outside a scroll clip. Include the old and new ring in damage when focus moves.

**Accept** when a clear, continuous keyboard indicator survives tight windows and nested clips at
all four scales. A changed-pixel count detects a missing ring but a few corner specks are
insufficient. Check the straight sides too. Add a pointer-only control case and keyboard focus
loss. See [Focus Visible](https://www.w3.org/WAI/WCAG22/Understanding/focus-visible.html).

## 2. Segmented control

### Light mode loses both labels while the selection moves

Start from [the settings fixture](../../src/ui/controls_test.zig#L28) with `panel = 0`, 420 × 260,
default motion and light theme. Settle, then call `clickChoice("Panel position", "Bottom")`.
Advance the fake clock to 0, 16, 24, 30, 31, 32, 40, 48, 64, 80, 96, 112, 128, 144, 160 and
200 ms after the click. Build one frame at each time. Use differences between successive times
for `advance`. Keep the harness's full-redraw comparison on.

At **32 ms** the selection is 0.513 of the way across. At 1×, the intended Left ink is
`#8A8C8F` and Bottom is `#909194`. Even the best sampled backgrounds give only 2.695∶1 and
2.519∶1 respectively. At 16 ms, part of Bottom already measures 1.069∶1 against blue.

| Scale | Light-mode stroke samples below 4.5∶1 at 32 ms | Dark-mode samples below 4.5∶1 |
|---|---:|---:|
| 1× | 167 of 167 | 0 of 167 |
| 1.25× | 260 of 260 | 0 of 260 |
| 1.5× | 464 of 464 | 0 of 464 |
| 2× | 818 of 818 | 0 of 818 |

**How to reproduce the measurement.** Replay the same list to a second XRGB canvas with the
theme background and no text renderer. For each of the two text commands, copy the run, set
its ink to white, clear a separate ARGB canvas to transparent and use
[Renderer.drawRun](../../src/text/render.zig#L132) at the original coordinates. At mask alpha ≥ 230,
compare the original opaque run colour with the text-free background at that location. This
samples actual stroke locations without treating font smoothing as a contrast failure.

[The selection](../../src/ui/segmented.zig#L378) moves as a shape. [The labels](../../src/ui/segmented.zig#L421)
each use a single interpolated colour based on the selection's distance from the choice. The
blue shape can be under half a word while the rest sits on the pale track. The intermediate
grey ink works poorly on both. Changing only the timing leaves the same unsafe combinations.

**Verified fallback.** In the temporary copy, using the destination for the painted selection
immediately instead of the intermediate slide position eliminated the low-contrast samples for
both labels at the listed times and scales. At 32 ms and 1×, Left reached 13.345∶1 and Bottom
6.535∶1. This was a diagnostic change. If choosing that behaviour, stop scheduling unused animation
frames as well.

**Preferred design to try.** Keep the labels on a stable surface and animate an underline or
other selection marker below them. If the filled moving shape is essential, paint each portion
of the label using the matching foreground on its side of the shape. Match the actual rounded
mask, clipping and fractional position. Test fast reversals, jumps across several choices,
a disabled middle choice, truncation and reduced motion.

### Dark mode needs a clearer selection cue

In dark mode the text survives the move. The selected blue fill itself against the surrounding
track measures 2.225∶1 at rest, 2.599∶1 hovered and 1.753∶1 pressed. The selected and unselected
labels are both near white. This leaves little help for someone who cannot distinguish the blues.
A keyboard focus ring cannot double as a permanent selection cue.

There is a mathematical constraint here. With white labels at 4.5∶1, a solid selected fill must
have relative luminance at most about 0.1833. To reach 3∶1 as a lighter shape on `#2F343E`, the fill needs
luminance ≥ 0.20224. Even black reaches only 1.682∶1 against this track. Brightening
the blue alone cannot satisfy both targets. Add a distinct, sufficiently bright mark inside
the selection or change the foreground and fill together. Keep focus visually separate.

## 3. Toggle

**Measured.** In the same 420 × 260 settings fixture at 1×, start with “Focus follows the mouse”
off. Set the model value `follows` to true and build at the current fake time. Advance to the
times below with no hover or press. Read the middle of the moving knob and the flat part of the
track at the opposite end, away from the knob's shadow.

| Time from change | Knob | Track | Contrast |
|---|---|---|---:|
| 0 ms | `#5F6572` | `#E3E6EB` | 4.674∶1 |
| 16 ms | `#8D919A` | `#ACC0EB` | 1.729∶1 |
| 27 ms | `#A7AAB1` | `#8EABEB` | 1.016∶1 |
| 32 ms | `#B1B4BA` | `#81A3EB` | 1.207∶1 |
| 64 ms | `#E1E2E4` | `#497CEB` | 3.019∶1 |
| 150 ms | `#FFFFFF` | `#2563EB` | 5.169∶1 |

At 27 ms the sampled pixels were (210, 118) and (228, 118). The knob still has a shadow and
moves, so the numbers describe the loss of lightness separation between the two fills. They
do not measure how many users can still find the knob.

[Toggle.look](../../src/ui/toggle.zig#L174) blends both colours using the same
[slide progress](../../src/ui/anim.zig#L28). In light mode the knob starts darker than the track
and ends lighter. A continuous transition between those pairs must pass through equal luminance.
A different easing curve can only move the crossing. Sampling the state function every millisecond
with the default 150 ms ease-out gave less than 3∶1 from 7 through 63 ms inclusive. The lowest
values with hover or press held were 1.008∶1 and 1.012∶1. Dark mode kept its knob lighter
throughout the sampled sweep.

**Verified alternative.** Keep the knob's [position](../../src/ui/toggle.zig#L224) continuous.
In `look` only, choose both off colours for progress below 0.5 and both on colours thereafter.
The light-mode minima for the same sweep became 4.674∶1 at rest, 4.289∶1 hovered and 3.894∶1
pressed. The tradeoff is a visible colour step. Compare that with a permanent contrasting rim
or a redesigned pair that keeps the same polarity throughout. Do not assume a faint shadow
can carry the whole state.

**Accept** when the knob or its continuous outline maintains 3∶1 against its actual track.
Test both directions, hover during release, reversals near the midpoint and reduced motion.
Check the outside silhouette independently. The dark on-track against the window reaches
2.975∶1 at rest and 2.344∶1 pressed. The knob position must remain clear without relying on hue.

## 4. Glass and blur

The current implementation addresses several issues from the
[earlier blur review](research-2026-12-24-blur.md).
[Chrome.glassy](../../src/surface/chrome.zig#L114) combines the app's glass preference with the
display capability. [Chrome.blur](../../src/surface/chrome.zig#L123) tracks the submitted region
and signals when the window needs repainting. [The recovery test](../../src/surface/tests.zig#L2113)
exercises clearing, failures, a new window and capability changes. Keep those improvements.

The [frameless example](../../src/surface/docs_test.zig#L97) clears to `#20242C` at 88% when
glassy and to solid otherwise. The [simpler glass snippet](../../src/surface/docs_test.zig#L276)
picks its background once. Its [message handler](../../src/surface/docs_test.zig#L44) discards
the display event. For a long-lived window, re-evaluate the material when the capability or
preference changes and repaint the affected area. [The standard runner](../../src/run/root.zig#L183)
still uses the [opaque default](../../src/surface/surface.zig#L96). The following is a stress test
for apps combining controls with glass, separate from the ordinary runner.

### What breaks first

I put the standard plain button's fills on the example's dark tint over white. For a light
counterpart I used `Theme.light.background` (`#F4F5F7`) at 88% over black. The light counterpart
is a proposed test fixture. A normalized blur of a uniform field leaves it unchanged.

| Foreground or cue, contrast to 1 | Dark glass over white | Light glass over black |
|---|---:|---:|
| Main text on bare panel | 9.527 | 11.698 |
| Dim text on bare panel | 5.564 | 5.484 |
| Plain blue label at rest | 5.064 | 4.696 |
| Plain blue label on hover | 4.047 | 4.210 |
| Plain blue label on press | 3.415 | 3.748 |
| Same press with `Theme.text` | 6.425 | 9.339 |
| Off-track edge against panel | 2.188 | 2.397 |

**Reproduction.** Clear a 64 × 36 ARGB canvas to the tint. Draw a radius-8 box across it with
the plain fill, hover or pressed colour. Sample its interior at (32, 18) before drawing text.
Composite that premultiplied pixel over the opaque backdrop, then compare the intended opaque
label with the result. Dark pressed gave `0xE43A3D43` in the app and `#55585E` over white.
Light pressed gave `0xE4C0C2C3` and `#C0C2C3`. This models ZUI's encoded-channel blending.
A compositor that blends in linear light or colour-manages the window can produce different results.

**Repair locally.** Use `Theme.text` for plain actions on these materials and retain a separate
focus cue. Across the 101 × 101 hover/press grid the replacement's minimum was 6.346∶1 dark
and 9.339∶1 light. The dim colour is unsafe on these pressed fills, reaching 3.753∶1 dark and
4.378∶1 light. If an accent label is important, give the control a local opaque backing.

For the off-track edge, candidate glass-only colours `#929AAA` dark and `#686F7B` light reached
3.740∶1 and 3.547∶1 against the respective stressed panels. Check the track interior and round
corners before adopting them. A stronger local edge costs no extra blur pass.

**Accept** after testing the same controls over both flat extremes, a bright document, a terminal,
saturated wallpaper and moving text. Sample behind the strokes, including any sheen. Keep the
foreground opaque. If the backdrop cannot be inspected, use a bounded tint or solid backing.
Check blur on → off → on while the app is idle. Increased contrast should have a solid option
independent of reduced motion. Do not capture the desktop or add a per-frame contrast scan to
ordinary applications.

## 5. Glow and layered rows

[Glow](https://github.com/fakelozic/ryokenstein/tree/main/ryo-style/look) is the optional shared app palette, separate from `ui.Theme`.
Its [contrast test](https://github.com/fakelozic/ryokenstein/tree/main/ryo-style/look) checks eight foregrounds on four base surfaces
and a selection over the window. This is a good start. The two translucent colours `fade`
and `sel` can also be drawn on cards, raised surfaces and popups.

I composited one overlay at a time with `Canvas.blendAt`, starting from each opaque base.
These are combinations the palette allows. I did not inspect individual apps for these pairings.

| Theme and layers | Resulting background | Foreground | Contrast |
|---|---|---|---:|
| Dark raised surface alone | `#20222C` | `dim` | 4.618∶1 |
| Dark raised surface + hover | `#2A2C35` | `dim` | 4.057∶1 |
| Dark raised surface + selection | `#372A2C` | `dim` | 4.004∶1 |
| Dark popup + selection | `#312425` | `dim` | 4.346∶1 |
| Light flat card + selection | `#E8DBDC` | `dim` | 4.155∶1 |
| Light flat card + selection | `#E8DBDC` | `sub` | 4.394∶1 |
| Light flat card + selection | `#E8DBDC` | `hot` | 4.119∶1 |
| Light flat card + selection | `#E8DBDC` | `good` | 4.183∶1 |

**Repair.** On the dark selected raised row, moving supporting text from `dim` to `sub` gives
5.603∶1. On the light selected flat row even `sub` falls short. Switching to `txt` gives 8.558∶1 there.
Reserve `hot` for the [2 px selection mark](../concepts/drawing.md#the-glow-look). A coloured mark
can be useful at 3∶1 while text in that same colour needs 4.5∶1. Keep the solid plate behind
words over the decorative blue and orange picture.

**Accept** by enumerating allowed base × overlay × foreground combinations. Include selected
plus hovered if the app stacks both. Specify which roles are allowed on each surface, and test
the actual quantized result. If an overlay is meant only for the window, narrow its documentation
and give raised rows a deliberate alternative.

## 6. Drawing and theme support

### Measure what the renderer delivers

- [draw.color.contrast](../../src/draw/color.zig#L154) expects two opaque colours and ignores
  alpha. [ui.theme.over](../../src/ui/theme.zig#L191) is a useful float approximation over an
  opaque base. For translucent layers, retain premultiplied bytes through the whole stack and
  composite onto the final opaque surface before measuring. Do not compare the RGB of a
  transparent pixel directly with its neighbour.
- The current sRGB transfer function uses the older 0.03928 cutoff. Align it with
  [W3C's 0.04045](https://www.w3.org/WAI/WCAG22/Techniques/general/G18) when touching the
  colour helpers. No 8-bit sRGB code lies between these cutoffs. This cannot explain the
  measured failures.
- [Border.on](../../src/draw/canvas.zig#L66) targets a ratio of 3 raised to the requested strength
  against the fill. It searches in floating point before byte rounding. In a 26 × 26 XRGB box
  with radius 6 and strength 1 at 1×, I sampled (13, 0) for all 256 neutral greys. **122 landed
  below 3∶1**, with a minimum of 2.968∶1 on `#202020`. White gave a `#959595` edge at
  2.995∶1. These are small rounding misses. The [existing test](../../src/draw/canvas.zig#L5464) allows them.
  For an essential outline, verify the quantized colour against the relevant adjacent surface
  and step to a passing value with margin. [Border.lit](../../src/draw/canvas.zig#L73) intentionally
  weakens one end of the gradient. Use it for depth, with a separate state cue when needed.
- [Canvas.Tone](../../src/draw/canvas.zig#L397) and [text rendering](../../src/text/render.zig#L145)
  adjust partial coverage. Keep legibility checks for fine strokes separate from nominal colour
  ratios. Compare Inter Medium and Bold, small symbols and moving text at 1× through 2×.
  Do not require every antialiased edge pixel to pass the full foreground threshold.

### Respect the user's contrast preference

[The portal](../../src/dbus/portal.zig#L113) already exposes colour scheme, accent and a high-contrast
preference. [The runner](../../src/run/root.zig#L94) honours an explicit theme first. Otherwise it picks
light for `ZUI_THEME=light` and dark for anything else. The runner does not follow the portal. The
[theme guide](../concepts/ui.md#theme) notes the missing scheme integration. Narrow its contrast
claim to the checked state endpoints and backgrounds.

A practical next step is an opt-in appearance resolver. Keep explicit app and user overrides,
and resolve light/dark and contrast independently. An elevated-contrast variant should strengthen
functional edges and focus, retain visible selection marks, keep inactive information readable
and give text a solid backing where necessary. Preserve quiet decorative separators.
Validate any user accent separately as text, fill and focus ink.

When a theme changes, keep the runner's clear colour and the UI's theme in sync. Update both
references or give them the same long-lived resolved value. Call [Ui.invalidate](../../src/ui/ui.zig#L603)
so the entire background is repainted. Test a background-only change and return to idle. Keep
desktop integration in the platform layer and colour resolution testable without a live bus.

## Verification before merging

1. Add deterministic regressions next to the [control tests](../../src/ui/controls_test.zig#L1083)
   and [theme tests](../../src/ui/theme.zig#L200). Include keyboard, pointer, interrupted motion,
   reduced motion, both layouts and fractional scales. Keep full versus partial redraw checks.
2. Run the six suites above and inspect changed goldens before accepting them. Check clipping,
   keyboard cues and selection in greyscale as well as colour. Compare the CPU and optional
   GPU paths for any change to shared edge or text rendering.
3. Verify glass on a real desktop with blur enabled and unavailable. Test bright and dim rooms
   and higher-contrast preferences with actual users where possible. Record which measurements
   came from the application's own buffer and which came from the composited result.
4. Keep the checks in tests or theme setup. These findings require no new full-window texture,
   GPU requirement, continuously running sampler or extra idle wakeup.
