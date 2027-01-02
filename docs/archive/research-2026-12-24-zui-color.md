# Color in ZUI

24 December 2026 · ZUI `de9077e5a1e3` · Zig 0.17.1 · Linux, CPU canvas and GPU painter

**Keep the built-in solid themes. Make the rules for translucent surfaces explicit.** The standard themes have strong reading contrast and the Glow palette already pairs its orange with different lettering in light and dark modes. The highest risks are an opaque window accidentally using a glass theme, a border calculated against the wrong fill, and a desktop blending the window differently from ZUI’s tests.

For a budget IPS display, I would keep the quiet surfaces and strengthen the cues that carry meaning. A selected row needs its marker. A dialog needs separation from the card underneath. A warning needs a symbol or label. Increasing saturation across the whole palette would leave all three problems in place.

This review applies the [independent digital color research](research-2026-12-24-digital-color.md) to the current code. The [earlier contrast review](research-2026-12-24-contrast.md) describes older revisions. Several important findings there have since been addressed. No production code changed in this review.

## What to fix first

| Priority | Location and decision | Acceptance check |
|---|---|---|
| 1 | [Glass and window format](#1-glass-needs-a-window-policy) — make one place decide whether a window can use glass. | XRGB, missing blur and increased contrast all choose the original opaque theme. Inspect dark glass over white under both final blend models. |
| 1 | [Borders](#2-a-translucent-fill-breaks-the-border-guarantee) — limit the current guarantee to opaque fills. Provide a way to resolve a known backdrop or choose an opaque edge. | Use the rendered interior and straight edge on black and white. Never claim 3∶1 for the measured 2.73∶1 case. |
| 2 | [Glow](#3-the-glow-palette) — keep selection and hover mutually exclusive, retain the 2 px mark and separate status by shape. | Selected text still reads under the pointer. Grayscale preserves the selected item and status. |
| 2 | [Custom themes](#4-built-in-and-custom-control-colors) — validate paired colors and actual state combinations when authoring a theme. | An orange primary button with white text produces a useful warning. A stronger theme still gets checked. |
| 3 | [Color handling](#5-from-a-color-to-a-pixel) — explain fade versus interpolation and declare the SDR baseline at import, export and presentation. | Test a colored fade, profile-tagged input and a tagged screenshot on a second display. |

## 1. Glass needs a window policy

### The default runner is opaque

[Theme.glass](../../src/ui/theme.zig#L150) changes a theme value. It sets the background alpha, switches plain actions to the main text color and adjusts edges. It has no window, compositor or accessibility state to consult.

[The runner](../../src/run/root.zig#L184) leaves the [surface format](../../src/surface/surface.zig#L97) at XRGB8888. [Canvas.clear](../../src/draw/canvas.zig#L497) calls [opaqueOf](../../src/draw/canvas.zig#L1922), which keeps the premultiplied RGB bytes and sets alpha to 255. This is equivalent to flattening the background over black. A theme change alone cannot turn on glass.

| Input | Original solid | ARGB clear at 88%, premultiplied AARRGGBB | XRGB clear at 88%, visible RGB |
|---|---|---|---|
| Dark | `#1B1E24` | `E0181A20` | `#181A20` |
| Light | `#F4F5F7` | `E0D7D8D9` | `#D7D8D9` |

The light case is an easy diagnostic. A pale window becomes a flat gray window. If a user reports dull colors in this situation, check the surface format before changing monitor settings.

**Action.** Keep the current opaque runner default. In a custom window using [Chrome](../../src/surface/chrome.zig#L112), derive the appearance from the original solid theme every time. Apply glass only when the surface is ARGB, the user permits transparency, increased contrast is off, and `Chrome.glassy` is true. That helper checks the request and the compositor’s blur capability. Have the owner also request the blur region, avoid declaring glass opaque and invalidate the whole window when switching. `stronger().glass(0.88)` still returns an alpha of 0.88. The caller must enforce the solid fallback.

### The desktop gets the last blend

The [existing glass test](../../src/ui/theme.zig#L312) correctly exercises ZUI’s byte-based source-over arithmetic. I took the same window pixels and changed only the final blend against the desktop. I tested 4,913 SDR backdrops for each model. The second model unpremultiplies the window RGB, decodes both colors to linear light, blends, then encodes and rounds. All operations inside ZUI stay unchanged.

| Minimum contrast on dark glass | ZUI byte blend, 88% | Linear final blend, 88% | Linear final blend, 95% |
|---|---:|---:|---:|
| Body text on panel | 10.40∶1 | 5.18∶1 | 8.37∶1 |
| Supporting text on panel | 6.07∶1 | **3.02∶1** | 4.89∶1 |
| Outer focus ring on panel | 5.53∶1 | **2.75∶1** | 4.45∶1 |
| Track border on panel | 4.04∶1 | **2.01∶1** | 3.25∶1 |
| Chosen edge on panel | 4.64∶1 | **2.31∶1** | 3.74∶1 |
| Pressed plain button label | 6.91∶1 | 4.73∶1 | 6.84∶1 |

On a white backdrop, the dark 88% window resolves to `#37393F` under the first model and `#656668` under the second. The second model leaves supporting text below 4.5∶1 on 1,137 grid colors and the outer focus ring below 3∶1 on 64. A clipped ring has its own [opaque separator](../../src/ui/ring.zig#L37) and is a different case. The body text still clears 4.5∶1, though it misses ZUI’s preferred 7∶1 on some backgrounds.

Light glass behaved differently. At 88%, supporting text measured at least 5.48∶1 and the track border at least 3.80∶1 across the two models. There is no reason from these measurements to increase opacity equally in both modes.

**Decision.** Keep 88% where the existing blend model has been confirmed. For uncertain environments, test 95% dark coverage as a candidate or keep the reading area opaque. At 94%, the dark track border reached only 3.05∶1 in the second model, leaving little margin. The 95% result covers the six combinations above. It is not a universal safe alpha for arbitrary themes, effects or every animation frame.

The second model is a stress test. It does not identify the user’s compositor or reproduce a specific monitor. Blur cannot remove a sufficiently broad, uniformly white area. Test white and black even when the usual wallpaper is dark. For moving content also test a bright photograph passing behind the focused control.

## 2. A translucent fill breaks the border guarantee

[Border.on](../../src/draw/canvas.zig#L66) finds a black or white hairline with a target contrast of 3 raised to the requested strength. [Edges.of](../../src/draw/canvas.zig#L87) sets the fill alpha to 1 before searching. The [current tests](../../src/draw/canvas.zig#L5419) vary the backdrop but use opaque fills. The [drawing guide](../concepts/drawing.md#L126) describes the result as independent of wallpaper.

I drew a 33 × 33 square at 1× with `.border = .on(fill, 1)` and an 88% fill. I read the middle of the top edge and the center of the square from the CPU canvas. There are no curved corners, glyphs or display transformations in this experiment.

| Fill and background | Interior | Edge | Measured ratio |
|---|---|---|---:|
| Dark over black | `#181A20` | `#65666A` | 3.033∶1 |
| Dark over white | `#37393F` | `#7A7B7F` | **2.730∶1** |
| Light over black | `#D7D8D9` | `#7D7D7E` | **2.881∶1** |
| Light over white | `#F6F7F8` | `#8F8F90` | 3.012∶1 |

At 50% coverage the dark fill over white fell to 1.58∶1. This failure occurs in ordinary ZUI drawing, independently of the compositor experiment.

**How to handle it.** Document the opaque-fill precondition on `Border.on` and `Border.lit`. For a known solid background, resolve the actual interior with `fill.premultiplied().on(background.premultiplied()).straight()`, choose an edge from that color and test the final rendered bytes for rounding. For an unknown desktop, use a bounded opaque backing or an explicit two-tone indicator. Check the outside neighbor too if it is needed to find the control. A decorative lit edge can remain subtle.

The least risky change is to update the guarantee and add regression cases first. Avoid changing the appearance of existing opaque borders or searching the wallpaper for every pixel.

## 3. The Glow palette

ZUI has two color systems. [Glow](https://github.com/fakelozic/ryokenstein/tree/main/ryo-style/look) is an optional palette for custom screens. [Theme](../../src/ui/theme.zig#L43) supplies the stock widgets. There is no automatic mapping between them. Glow uses blue and orange alongside cool neutrals and separate status colors. The widgets use blue for their primary action. Both can work. A screen combining them should explicitly decide which hue carries the primary action and which denotes selection.

### What holds up

The [Glow tests](https://github.com/fakelozic/ryokenstein/tree/main/ryo-style/look) check eight foregrounds on four surfaces in three states per appearance. I repeated those 192 pair checks using the actual premultiplied bytes. Both palettes pass the intended 4.5∶1 floor.

| Appearance | Weakest intended pair | Contrast | If hover is painted over selection on that surface |
|---|---|---:|---:|
| Dark | `dim` on selected `elev`, `#8F94A8` on `#372A2C` | 4.555∶1 | 3.999∶1 |
| Light | `good` on selected `flat`, `#007053` on `#E8DBDC` | 4.531∶1 | 4.197∶1 |

The last column deliberately violates the [one-overlay rule](../concepts/drawing.md#L304). It is a misuse test. Give selection priority over hover, including while animating. Prefer one row-state function that returns the active wash and marker together. That keeps app code from accumulating both overlays.

The orange fill is a good example of theme-specific foregrounds. Dark Glow uses orange `#FF8045` with near-black `#1F0A02` at 7.64∶1. Light Glow uses deeper orange `#B33500` with white at 6.13∶1. White on the brighter orange would give only 2.49∶1. Keep `hot` paired with `hot_ink`.

### What deserves attention on an inexpensive IPS screen

- **Selection.** The selection wash against the four base surfaces ranges from 1.10∶1 to 1.15∶1. The orange line against the selected surface reaches at least 4.55∶1. Retain the documented 2 px marker even on narrow or clipped rows. Use a check or shape when a mark could be mistaken for another state.
- **Status colors.** Light Glow’s `good` and `bad` are only 1.037∶1 apart in luminance. Orange `hot` and green `good` are 1.005∶1 apart. Each can be readable against the background while a red dot and green dot still become ambiguous in grayscale. Label success and failure or use a check and an error symbol. Charts also need markers, direct labels or line patterns.
- **Depth.** Dark `flat` is `#1A1C24` and `pop` is `#1A1C25`. That is a single blue-channel step, about 1.001∶1. A menu can disappear into a card if fill alone carries the separation. Add a distinct outline, spacing or a reliable shadow where these meet. Avoid globally brightening every elevated surface.
- **Supporting text.** On the weakest dark selection, using `sub` instead of `dim` raises contrast to 5.60∶1. On the weakest light selection, `sub` reaches 5.13∶1. For important status text, `txt` plus a colored symbol gives 8.50∶1 and 8.56∶1 respectively. Try these existing roles before changing the palette. Keep a solid plate under writing where the decorative [Glow light](https://github.com/fakelozic/ryokenstein/tree/main/ryo-style/look) would otherwise show through.

**Daylight stress model.** For a hypothetical SDR panel emitting 0.12 nits at black and 120 at white, I computed emitted luminance as `0.12 + 119.88 × Y` with sRGB relative luminance Y. Dark Glow’s `bg` and `flat` have a physical luminance ratio of 1.91∶1 in darkness. Adding 3 nits of uniform reflected light to each reduces it to 1.19∶1. This illustrates how a gentle surface step can disappear. It is a different quantity from a WCAG ratio. The model does not measure the BenQ or map its brightness setting of 57 to nits.

## 4. Built-in and custom control colors

### Solid controls are in good shape

I evaluated [button.look](../../src/ui/button.zig#L173) for all three button kinds in both appearances and both contrast modes. Each hover and press factor independently took 101 values from 0 to 1, including combinations a real interaction may never visit. That gives 122,412 enabled combinations. The check uses the interior fill over the theme background and the intended full-coverage label color. It excludes glyph edges and any physical display changes.

| Result on solid theme | Dark | Light | Dark stronger | Light stronger |
|---|---:|---:|---:|---:|
| Main text | 15.038∶1 | 15.305∶1 | 15.038∶1 | 15.305∶1 |
| Supporting text | 8.783∶1 | 7.175∶1 | 11.647∶1 | 10.768∶1 |
| Focus against window | 7.993∶1 | 6.143∶1 | 7.993∶1 | 6.143∶1 |
| Lowest enabled button label | 4.805∶1 | 4.827∶1 | 4.805∶1 | 4.827∶1 |
| Lowest disabled button label | 4.024∶1 | 2.939∶1 | 7.957∶1 | 6.649∶1 |
| Normal button edge against window | 1.604∶1 | 1.298∶1 | 6.804∶1 | 5.840∶1 |

The light normal button’s hovered fill is `#F4F4F4` against `#F4F5F7`, just 1.008∶1. On dark, the primary fill against the window is 2.975∶1 at rest and 2.344∶1 pressed. These are fill comparisons. They are not proof that every button fails accessibility requirements. A visible label can identify a control. When its boundary supplies essential information, give it a distinct edge. The stronger mode already does much of this well. Place explanations of unavailable actions in readable supporting text.

For interpretation, see the W3C guidance on [text contrast](https://www.w3.org/WAI/WCAG22/Understanding/contrast-minimum.html), [necessary non-text cues](https://www.w3.org/WAI/WCAG22/Understanding/non-text-contrast.html) and [color as a signal](https://www.w3.org/WAI/WCAG22/Understanding/use-of-color.html). These are useful SDR design references. Inactive controls have exceptions. The numbers alone do not certify a native interface.

### Keep the recent changes

- [Switches](../../src/ui/toggle.zig#L174) detect when knob and track would exchange luminance order. They switch color pairs together halfway through the motion, keeping the knob visible.
- [Segmented controls](../../src/ui/segmented.zig#L412) draw alternate label colors on the two sides of an opaque moving selection. A translucent custom selection takes a different path. Include it in custom-theme tests.
- [Focus rings](../../src/ui/ring.zig#L15) can move inside the visible area and add an opaque gap. [Rendered tests](../../src/ui/contrast_test.zig#L15) cover both appearances and stronger variants at 100%, 125%, 150% and 200%. The moving-label check allows narrow strips at a crossing edge and samples nearly fully covered glyph pixels.
- [Theme changes](../../src/ui/ui.zig#L606) invalidate the display when the theme pointer changes. Call `invalidate` after editing a theme in place. Keep it alive while referenced.

### A theme needs pairs and states

[Desktop preferences](../../src/dbus/portal.zig#L245) include appearance, contrast and an optional sRGB accent. The [standard runner](../../src/run/root.zig#L94) uses a supplied theme or `ZUI_THEME` and `ZUI_CONTRAST`. Reading or following the portal is an app integration decision. A portal accent has no associated guarantee for the current text color.

**Reproduced custom case.** Replacing only `Theme.dark.primary.fill` with `#FF8000` leaves the white label at 2.518∶1. Calling `stronger()` leaves it at 2.518∶1. The dark window text alternative `#1B1E24` gives 6.63∶1 on this fill, but the unchanged hover and pressed states are still blue. Check the entire state family together, including the midpoint. The [stronger method](../../src/ui/theme.zig#L134) uses fixed mixes and preserves fills. The [guide’s wording about any theme](../concepts/ui.md#L273) should distinguish tested defaults from arbitrary inputs.

**Recommended API work.** Add an opt-in theme validation helper for development and tests. Report the role, state, resolved foreground/background and failing ratio. Check text, edges, switches and segmented selections, including which tokens reuse `primary.text`. For app accents, start with the nearest acceptable lightness for a chosen foreground, then tune hover and press together. Preserve hue where practical and reduce chroma to fit sRGB. If a color cannot work as an interactive fill, keep it as a decorative accent. Generate and validate the palette when the theme changes, outside paint loops.

## 5. From a color to a pixel

### What the renderer does

| Stage | Current behavior | Implication |
|---|---|---|
| [Color input](../../src/draw/color.zig#L9) | Straight RGBA floats in the range 0–1. Hex inputs normalize channel bytes. | The type carries no profile or gamut metadata. Treat design tokens as SDR sRGB. |
| [Pixel conversion](../../src/draw/color.zig#L97) | Clamp, premultiply and round to 8-bit channels. [Premul.on](../../src/draw/color.zig#L142) composites those bytes. | ZUI’s normal source-over operates on encoded values. A half-white fill on black is `#808080`. |
| [Contrast](../../src/draw/color.zig#L161) | Decode sRGB, compute relative luminance, then compare. The helper ignores alpha. | Resolve the background and translucent foreground first. Passing two raw alpha colors to `contrast` gives a misleading answer. |
| [Tone](../../src/draw/canvas.zig#L369) | Partial coverage at edges gets a separate correction. The default factors are 0.3 for light ink and 0 for dark ink. | Fine strokes and lettering need rendered checks as well as token checks. Tone cannot repair an unreadable filled panel. |
| [Gradients](../../src/draw/canvas.zig#L2899) and [resizing](../../src/draw/resize.zig#L101) | Canvas gradients interpolate premultiplied channels and dither fractional steps. Resizing constrains channels to their alpha. | Preserve the existing handling of transparent edges. Test broad low-chroma ramps for banding on the BenQ. [COLR glyph gradients](../../src/text/colr.zig#L8) use their own convention. |
| [GPU painter](../../src/gpu/maker.zig#L1) | Shapes and glyphs use [shader blending](../../src/gpu/shape.frag#L76). The canvas prepares other content including gradients and color emoji. | CPU and GPU largely share the same color behavior. The shader estimates covered edges using the inferred background. Overlapping ink can differ. |

**Avoid a global change to linear blending.** It would change established fills, tints, overlays and screenshot baselines. Keep contrast computation linearized as it is. If more perceptually even ramps are needed, generate candidate stops in Oklab or OKLCH, convert to sRGB and measure the result. The canvas accepts [up to four stops](../../src/draw/canvas.zig#L274). Measure whether a baked ramp is worthwhile before adding work per pixel.

### Fading, mixing and layering

[Color.fade, withAlpha and mix](../../src/draw/color.zig#L49) have different purposes. `fade(k)` multiplies alpha, `withAlpha(a)` replaces it, and `mix` interpolates straight channels including alpha. `brighter` and `darker` scale RGB using the maximum channel. They do not promise equal perceptual steps across hues.

I measured a fade from opaque red toward transparent black, with pixels written as premultiplied AARRGGBB.

| Operation | Midpoint | Meaning |
|---|---|---|
| `red.mix(.transparent, 0.5)` | `80400000` | Both the straight red component and opacity are halved. |
| `red.fade(0.5)` | `80800000` | The source remains saturated red while its opacity drops. |
| Canvas gradient from red to transparent, middle of 33 rows | `7F7F0000` | Red tracks alpha, with one byte of rounding or dithering. |

These results follow the documented operations. Use `fade` for disappearing content. [Button transitions](../../src/ui/button.zig#L199) already borrow the visible endpoint’s hue when the other is clear. Reuse that convention for simple fades. For partially transparent endpoints with different colors, interpolate premultiplied channels if the intent is to match a canvas gradient.

Opacity on a panel’s fill leaves its text solid. Fading every child separately changes intersections. Two 40% layers retain only 36% of the original background, yielding 64% combined coverage. For a real group fade, render the subtree once to transparent ARGB and draw that [image with opacity](../../src/draw/list.zig#L69). Prefer a bounded cached area for complex transitions. A full-window intermediate buffer has a real memory cost.

### Color management and image exchange

I found no explicit Wayland color-management binding in the reviewed [protocol list](../../protocols), and no per-output ICC conversion in the inspected presentation paths. The [Wayland color-management specification](https://wayland.app/protocols/color-management-v1) leaves untagged surface handling to the compositor and recommends sRGB. A successful buffer comparison cannot verify what the monitor emits.

[The PNG helper](../../src/draw/png.zig#L1) is scoped to screenshots and tests. The writer emits IHDR, IDAT and IEND. The decoder reads 8-bit RGB/RGBA and skips unrecognized ancillary chunks, including profile information. [Golden comparisons](../../src/draw/golden.zig#L7) work with straight RGBA and a two-step channel tolerance. They do not check color-managed presentation.

**Practical order of work**

1. Document sRGB as the intended SDR content space for ordinary UI colors and imported pixel buffers. Preserve the distinction between straight PNG bytes and premultiplied canvas pixels.
2. For a screenshot export path with known sRGB pixels, add an opt-in sRGB tag per the [PNG specification](https://www.w3.org/TR/png-3/). Test the chunk and unchanged decoded samples. Keep the small test codec’s scope clear.
3. Convert tagged wide-gamut assets to sRGB using a color-managed import path before giving them to an sRGB canvas. Assigning an sRGB tag to unchanged P3 samples can shift the color. Never bake the BenQ’s monitor profile into the shared palette.
4. If explicit output color management becomes a product requirement, prototype an sRGB surface description with a fallback for older compositors. Test moving the same window between outputs before pursuing wider-gamut rendering. Keep profile transforms out of widget paint code.

## 6. Checking the BenQ and Mac

ZUI currently targets [Linux and Wayland](../../README.md#L74). The Mac can act as a second display reference using a tagged export. It was not used as a native ZUI runtime here.

1. On the BenQ, start at the usual 57 setting in the ordinary room. Record the picture preset, display connection and whether adaptive adjustments are active. The number 57 does not specify a luminance. Check a grayscale ramp for clipped near-black and near-white steps.
2. Inspect a selected and hovered Glow row, a menu over a card, a focused light button, supporting text and a status pair. Repeat in brighter ambient light and at a slight angle. Check normal and stronger appearances independently.
3. For glass, compare the running window over black, white, a saturated image and scrolling content. Capture the **resolved** result as well as the original transparent window when possible. Viewing the transparent layer on another background changes the experiment.
4. Compare the same tagged, opaque sRGB reference on the Mac at a comparable apparent size. Use the appropriate display profile. Temporarily turn off adaptive white point and night modes for a controlled pass, then restore everyday settings. Recheck hierarchy, text, focus and state recognition.
5. If only one physical display loses a detail, inspect the input range, preset, reflections and display path. If the exported pixels already fail, fix the palette or layers. If only the live translucent window fails, investigate the compositor and the backing policy.

## 7. Verification and handoff

I ran the following in an isolated archive of the recorded revision, before adding temporary probes.

```sh
zig build test-ui test-draw test-text test-gpu test-card test-surface test-dbus test-run -j4 --summary all
```

**886 of 886 tests passed.** The breakdown was UI 281, draw 154, text 188, GPU 29, hardware card 10, surface 115, D-Bus 85 and run 24. [The card comparison](../../tests/card.zig#L197) rendered seven scenes over transparent and opaque backgrounds at five scales on the available NVIDIA driver. It allows limited byte differences and separately exercises overlapping ink. This checks the content of the buffers before display composition.

Additional Zig probes in the temporary archive exercised `button.look`, Glow’s foreground/surface combinations, `Canvas.clear`, `Canvas.box`, gradients, a custom accent and the actual bytes from `Theme.glass`. I used Python and NumPy for the desktop blend model and room-light illustration. No user monitor, colorimeter, native Mac build or live compositor measurement was involved.

### Reproduce the glass calculation

The following script takes ZUI’s measured premultiplied bytes. Its six contrast columns follow the dark glass table in section 1. Change the inputs if theme tokens change. The grid uses 17 equally spaced values per channel rounded to the nearest byte, with ties to even. Counts describe only this grid. Actual wallpaper frequencies will differ.

```python
import numpy as np

def decode(x):
    return np.where(x <= 0.04045, x / 12.92, ((x + 0.055) / 1.055) ** 2.4)

def encode(x):
    return np.where(x <= 0.0031308, 12.92*x, 1.055*x**(1/2.4) - 0.055)

def unpack(code):
    return np.array(list(bytes.fromhex(code)), dtype=float)

def luminance(rgb):
    return decode(rgb / 255) @ np.array([0.2126, 0.7152, 0.0722])

def ratio(a, b):
    x, y = luminance(a), luminance(b)
    return (np.maximum(x, y) + 0.05) / (np.minimum(x, y) + 0.05)

levels = np.rint(np.linspace(0, 255, 17))
grid = np.array(np.meshgrid(levels, levels, levels)).reshape(3, -1).T

def composite(code, linear):
    p = unpack(code)
    alpha = p[0] / 255
    if not linear:
        return p[1:] + np.floor((1-alpha)*grid + 0.5)
    light = alpha*decode(p[1:] / p[0]) + (1-alpha)*decode(grid / 255)
    return np.floor(255*encode(light) + 0.5)

dark = "F2F3F5 B8BCC6 8AB4FF 9499A3 88A3E8"
light = "1B1E24 4C5260 1D4ED8 656A75 2563EB"
for name, base, pressed, inks in [
    ("dark 88", "E0181A20", "E437383D", dark),
    ("dark 95", "F21A1D22", "F4383B3F", dark),
    ("light 88", "E0D7D8D9", "E4C0C2C3", light),
]:
    for linear in [False, True]:
        panel = composite(base, linear)
        values = [ratio(unpack(x), panel) for x in inks.split()]
        values.append(ratio(unpack(inks.split()[0]), composite(pressed, linear)))
        floors = [7, 4.5, 3, 3, 3, 4.5]
        print(name, linear, [float(round(v.min(), 3)) for v in values],
              [int((v < floor).sum()) for v, floor in zip(values, floors)])
```

### Regression tests worth adding

- [Canvas](../../src/draw/canvas.zig#L5419) — extend the opaque border test with 50% and 88% translucent fills over both extrema. Separate the existing opaque guarantee from the new handling of known and unknown backgrounds.
- [Theme](../../src/ui/theme.zig#L312) — retain the current byte-blend cases, add a linear final-blend stress case and check the actual fallback chosen by the caller. Add a custom accent whose text fails after `stronger()`.
- [Run](../../src/run/tests.zig#L427) and [surface](../../src/surface/tests.zig#L2164) — verify the chosen background on a default XRGB window and a custom ARGB window when blur or increased contrast changes during a frame.
- [Glow](https://github.com/fakelozic/ryokenstein/tree/main/ryo-style/look) — test the combined interaction at the row renderer. A selected row gaining hover must retain its selection color, readable text and marker. Keep status distinguishable without hue.
- [PNG](../../src/draw/png.zig#L207) — if a tagged export is introduced, assert the metadata and the decoded sample values independently.
