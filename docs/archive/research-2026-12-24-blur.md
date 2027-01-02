# Blur in ZUI

24 December 2026 · Reviewed at `630d59c4024b` · Zig 0.17.1 · Linux / Wayland

**Keep desktop blur in the compositor. Give the app one place to decide when glass is readable,
paint its tint and submit its visible shape.** ZUI already has the low-level pieces for a floating
panel. They work independently. A program can draw a translucent panel without getting blur,
request blur behind a completely opaque window, or clear blur and fail to restore it.

Start with one small launcher or menu on an ARGB surface. Keep ordinary app windows opaque by
default. The fixes below fit the CPU renderer and need no desktop capture, new GPU dependency or
per-window blur texture.

## Where to start

| Priority | Work | Done when |
|---|---|---|
| 1 | [Surface state and fallback](#surface-state-and-fallback) | Disable and restore blur at a fixed size, handle a failed request, resize from the first configure and keep the text readable throughout. |
| 1 | [Region accuracy](#region-accuracy) | A clipped panel requests only its visible shape. No panel silently disappears at a rectangle limit. |
| 2 | [Colour and layering](#colour-and-layering) | Both themes pass contrast checks with secondary labels and pressed controls over hostile backgrounds. |
| 2 | [Runner integration](#runner-integration) | A working example changes the actual effect. Opaque apps keep their existing behaviour and idle cost. |
| Separate | [Glow and shadow blur](#glow-and-shadow-blur) | Small glows fade smoothly and invalid radii are handled. Shadow work can proceed independently. |

All measurements below used an isolated copy. The existing suites passed **146 drawing, 110 surface
and 22 runner tests** with `zig build test-draw test-surface test-run --summary all`. Additional
temporary probes supplied the cases below. They are described here for conversion to regression
tests. No renderer or app changes are part of this review. Concurrent shadow edits changed the
canvas after the measurements. Canvas links point to the newer locations. Use the function names
if they move again. The region extractor and the desktop protocol path were unchanged.

## What gets blurred today

| Path | What actually happens | Control available to the app |
|---|---|---|
| Desktop behind a Wayland surface | ZUI requests a region. The compositor samples whatever lies behind that surface. | Shape, placement and whether to request it. ZUI paints the tint and foreground. |
| Content already painted in the same window | A translucent box blends with the earlier pixels. Those pixels stay sharp. | An opaque backing, a scrim or a separately prepared image. There is no general backdrop filter in the draw list. |
| A box shadow | CPU and GPU evaluate a softened silhouette outside the box. | Colour, offset, spread and blur in logical pixels. |
| A label glow | A CPU helper softens an alpha mask. A dither effect uses that mask. | Sigma in device pixels and the glow style. |

This distinction matters for a popover over an editor. If both are painted into a single buffer,
asking Wayland to blur the popover's rectangle cannot blur the editor text in that buffer. An opaque
editor also hides any effect behind the window. Use a solid popover for that case today.

### From the list to Wayland

1. [Display](../../src/surface/display.zig#L178) binds `ext_background_effect_manager_v1` if present.
   `display.effects` is the manager ID. [The capability handler](../../src/surface/display.zig#L286)
   updates `display.blur` and emits a change event. A read-only connection to the local session
   found the manager bound, the blur bit on and ZUI's KWin detection true. This says nothing about
   the exact filter or its cost. ZUI uses KDE globals for detection, with no legacy KDE blur backend.
2. [List.blurRegion](../../src/draw/list.zig#L285) records a rectangle, corner radius and exponent.
   **Radius describes the corner.** [CPU replay](../../src/draw/replay.zig#L254),
   [GPU Maker](../../src/gpu/maker.zig#L177) and [pixel damage](../../src/draw/damage.zig#L366) skip
   the command. That is appropriate for a compositor request.
3. The caller extracts logical rectangles via [draw.replay_mod.blurRegion](../../src/draw/replay.zig#L308)
   and converts their endpoints into x, y, width, height with
   [zui.surface.surface.rectsOf](../../src/surface/surface.zig#L716). Despite the `DeviceRect` type,
   these coordinates are whole **logical** pixels. Do not multiply by the buffer scale.
   The [surface guide](../concepts/surfaces.md#glass-and-blur) shortens the name to `surface.rectsOf`.
   With `const surface = zui.surface`, that misses the [inner module](../../src/surface/root.zig#L28).
4. Use [Toplevel.setBlur](../../src/surface/toplevel.zig#L510) for a window. It accounts for the
   [observed KWin geometry offset](../compositors.md#kwin-reads-the-blur-region-from-the-window-geometry).
   For a layer surface use its underlying [Surface.setBlur](../../src/surface/surface.zig#L699).
   It lazily creates one effect, copies a region into pending state, and accepts `null` to clear.
   Without the manager the call does nothing. With a manager it can queue a region even while the
   capability is off. Success alone cannot tell the app whether a background is being blurred.
5. A commit applies the pending region. The [vendored protocol](../../protocols/ext-background-effect-v1.xml)
   and [Wayland protocol reference](https://wayland.app/protocols/ext-background-effect-v1)
   leave the algorithm to the compositor. There is no portable slider here for sigma, saturation,
   brightness or noise. All requested rectangles form one region for the surface.

For a frameless, margin-free toplevel, [Chrome.blurRegion](../../src/surface/chrome.zig#L132) is
especially worth keeping. It fits whole logical rows to the device coverage of the actual corner,
breaking ties towards less blur. [Tests](../../src/surface/chrome.zig#L501) check 1×, 1.25×, 1.5×,
2× and 2.5×. [Chrome.opaqueRegion](../../src/surface/chrome.zig#L146) is deliberately stricter.
A pixel that looks mostly filled can still show the desktop.

## Surface state and fallback

### Reproductions

- **A fixed request misses a resize.** Run the [glass example test](../../src/surface/docs_test.zig#L259)
  with the scripted compositor's initial size set to 480 × 300 and `blur = false`. The app requests
  320 × 200 once. The committed region stays at 320 × 200. Pixels (2, 2) and (440, 240) in the
  480 × 300 buffer are both premultiplied `0x9913161A`, still 60% opaque. This is a minimal API
  example. Copying it into a resizable app leaves a strip outside the requested region and lets
  sharp desktop detail through when blur is off. With blur on, the same probe also returned
  320 × 200 for the larger window.
- **Turning blur back on can do nothing.** In the [surface harness](../../src/surface/tests.zig#L2087),
  create a floating 300 × 200 client-decorated ARGB window. Call `Chrome.blur`, commit and sync.
  The fake received 11 rectangles. Call `Toplevel.setBlur(null)`, commit and sync. The count is
  now −1, the fake's marker for no region. Call `Chrome.blur` again at the same size and scale.
  It returns false, and another commit leaves the count at −1. The direct clear bypassed the
  [cached geometry](../../src/surface/chrome.zig#L103). This is a problem when mixing two writers.
  It does **not** establish that every compositor forgets a pending region after a capability change.
- **Capability events reach the display.** Starting enabled, post flags 0, 0, 1 to the bound manager.
  The display produces 1, 0, 1 change events. At unchanged geometry `Chrome.blur` returns false
  each time. Its return value describes a geometry change, not the availability of blur.
  Apps using [layer.Set](../../src/surface/layer.zig#L620) also need to handle the display event
  themselves.
- **Failed requests poison the cache.** Exhaust local object IDs using the
  [existing test pattern](../../src/surface/tests.zig#L2976). The first `Chrome.blur` and
  [markOpaque(true)](../../src/surface/chrome.zig#L118) both return `TooManyObjects`. Release the IDs
  and retry unchanged. Together they queue zero bytes, blur returns false and the effect ID stays
  zero. Both caches were updated before the request succeeded.

### Suggested state rules

Use one owner for the final region of each surface. A call to set a second region replaces the first.
If a window contains multiple glass patches, combine their visible shapes before submitting once.
Keep the raw API available to clients that manage the entire policy.

| Situation | Paint | Surface action |
|---|---|---|
| Ordinary opaque app | Existing theme background | Keep XRGB and skip all blur work. |
| Glass requested, manager and capability present, transparency allowed | ARGB, translucent tint inside the panel, opaque content | Set the region. Remove stale opaque hints before showing translucent pixels. |
| No manager, capability lost, user disabled glass or higher contrast requested | Opaque theme fill inside the same silhouette | Clear a previously requested effect where possible. Mark only fully covered opaque pixels. |
| Capability returns while glass is still wanted | Restore the tint and repaint | Reapply the current shape even if size and scale are unchanged. |
| No visible glass patches remain | Repaint any changed fills | Send `null` once if a region had been set. |

Keep an app's preference separate from effective availability. A user who turned glass off should
not see it come back when the compositor changes. Reduced motion and reduced transparency deserve
separate switches. An opaque fallback can still have transparent outer corners and shadow margins.

- Track geometry independently from effect state. Losing blur must not stop corner damage on
  maximize or restore. Include surface lifetime, current logical shape, scale, margin offset and
  effective enablement in the relevant caches. Keep the [Chrome contract](../../src/surface/chrome.zig#L1)
  of a fixed look and no external shadow margin, or extend its cache keys along with its API.
- Update each sent-state cache only after its corresponding request succeeds. Keep pending work
  until a successful commit. On a failed send allow a retry. On a discarded, outdated frame,
  recompute the region for the next valid frame before committing.
- For a changed tint, damage the affected area and submit pixels, blur and opaque hints together
  with [present](../../src/surface/toplevel.zig#L484). Avoid a separate early commit that exposes
  stale translucent pixels. For a region-only change on an already mapped, current buffer,
  [Surface.commit(false)](../../src/surface/surface.zig#L606) suffices. Respect the role's configure
  and frame lifecycle. An unchanged idle window should enqueue nothing.

## Region accuracy

### A clip can leave blur outside a panel

Push a clip at (10, 8) of size 20 × 12. Add a square-cornered blur rectangle at (0, 0) of size
80 × 40, then pop. [Extraction](../../src/draw/replay.zig#L308) returned the entire 80 × 40.
The visible intersection covers 240 logical pixels. The request covers 3,200. The surplus can
show through transparent pixels outside a scrolling panel. Moving only the request to x = 4
changed its output to [4, 84) horizontally while the second frame's pixel damage was zero.

**Repair.** Reuse [ClipStack](../../src/draw/list.zig#L346) in a surface-bounded extractor. Intersect
the original shape's runs with each enclosing clip. Cutting the source rectangle first and then
rounding it creates new corners at the crop. Bound the row walk to visible rows before iterating.
For whole logical coordinates, start with scale one. At fractional scales test against the device
coverage of the drawn shape and clip, including half-pixel translations. The generic
[shapeRegion](../../src/draw/canvas.zig#L3735) currently snaps at 1× and samples logical centres.
It has no scale input. Reuse Chrome's fitting approach where visible mismatches justify it.

Keep two tests. Moving entirely within the same clipped result should send no new region. Moving
a visible edge across the clip should send a changed region even if the pixel damage is empty.
If compatibility requires raw, unclipped extraction, give the visible variant a distinct API
and document both behaviours.

### Three places can lose rectangles

1. In a fresh list add a 40 × 40 circle at the origin, radius 20 and exponent 2, then a 20 × 20
   square at (80, 0). With 64 slots the result uses 24. With one slot the first shape expands
   to its entire 40 × 40 bounds and the second disappears. The last run of a single shape can
   expand, but the next shape sees an empty slice. A returned length equal to capacity cannot
   distinguish exact fit from loss.
2. [rectsOf](../../src/surface/surface.zig#L716) also silently drops further nonempty rectangles once
   its output is full. Its existing test exercises this behaviour.
3. [Toplevel.setBlur](../../src/surface/toplevel.zig#L514) copies at most 256 rectangles when applying
   a nonzero KWin geometry offset. Send 257 distinct 1 × 1 rectangles at (20 + 2i, 20) to a
   600 × 200 floating window. With a 20 px margin the fake received 256, first at (0, 0).
   With zero margin or KWin detection off it received all 257. This is a client-side count.
   It does not imply a KWin limit. A single Chrome region fits its own 83-slot bound.

**Repair.** Report overflow explicitly or stream the visible runs into one temporary Wayland
region. Apply checked offsets while adding rectangles in [Display.region](../../src/surface/display.zig#L234)
to remove the 256-entry copy. Submit once after the region is complete. Multiple calls to
`setBlur` cannot append chunks. Coalesce identical adjacent rows. On a chosen work limit, use
an opaque fallback for the affected panel and clear stale blur. Never broaden an opaque hint
or input hit area to compensate for insufficient storage. Test 0, exact capacity and capacity + 1
at each boundary, as well as negative origins and changed margins with unchanged total size.

## Colour and layering

**Try a single 88% theme tint for a text-heavy popup, with opaque primary and secondary labels.
Use the normal foreground for plain button labels on glass.** This is a starting point for a
prototype, with an opaque fallback. It is not a universal opacity or a proposal to change the
global theme. The right amount depends on the foreground, the control state and the compositor.

### What the existing glass picture proves

[drawGlass](../../src/draw/tests.zig#L605) layers a 62% `#16161c` fill, a 10% white border, a
directional white sheen, a top highlight and a black shadow. The two white bars stand in for
content. [The golden renderer](../../src/draw/tests.zig#L560) renders only the app's pixels.
A passing glass golden cannot detect missing desktop blur or a misplaced Wayland region.

I replayed the 160 × 92 ARGB fixture at 1× over transparent, once in full and once with only its
first three commands (region, box and gradient). At x = 85 the extra top highlight is outside
both samples. I composited each version onto uniform white and black using `Canvas.blendAt` and
compared the resulting opaque colours with [draw.color.contrast](../../src/draw/color.zig#L155).

| Sample | Over white | Over black |
|---|---:|---:|
| 85% white bar, y = 30 | 4.04∶1 | 13.64∶1 |
| 40% white bar, y = 43 | 2.13∶1 | 3.84∶1 |

These are decorative bars. The problem would arise if their alpha values were reused for small
text. A normalized blur leaves a uniform white field white. Increasing blur alone cannot fix this.

### Test the actual controls

I used the [dark and light palettes](../../src/ui/theme.zig#L118), varying only the background alpha.
Dark used a white backdrop and light used black. These are stress cases for each palette.
For the [plain button](../../src/ui/button.zig#L190) I blended its state fill over the premultiplied
tint first, composited that result onto the backdrop, then measured the opaque label colour.
This is an 8-bit encoded-channel model of flat interiors, without sheen or text antialiasing.
It does not measure the desktop compositor's output, colour management or a particular monitor.

| Theme and tint | Main text | Dim text | Plain label at rest | On hover | On press |
|---|---:|---:|---:|---:|---:|
| Dark 88% | 10.395 | 6.071 | 5.525 | 4.376 | 3.673 |
| Light 88% | 11.698 | 5.484 | 4.696 | 4.210 | 3.748 |

Use [4.5∶1 as a test target for normal-sized text](https://www.w3.org/WAI/WCAG22/Understanding/contrast-minimum.html),
comparing unrounded values. The current [theme tests](../../src/ui/theme.zig#L200) use opaque
backgrounds. At 80% the light theme's dim text reached 4.484∶1, close enough to be misreported
as a pass after rounding. Even 95% light tint gave only 4.373∶1 for the pressed blue label.

**A local fix worked in this model.** At 88%, substituting `Theme.text` for the plain button's
blue label gave **6.911∶1 dark and 9.339∶1 light when pressed**. Keep the accent for the focus
ring or icon after checking its own contrast. If the blue label is essential, give the control
a local opaque backing and retest the state fills. Avoid dimming the whole panel, which fades
the foreground and the backing together.

### First visual experiment

- Use a small floating menu over a white document, a dark terminal, a saturated wallpaper and
  scrolling text. For a menu, compare the proposed tint with the opaque version. Keep long
  reading surfaces, forms and the main settings area solid.
- Paint one tinted backing per panel. Give children local state fills. An 88% fill applied twice
  leaves only 1.44% of the backdrop. Stacking requests on a single surface cannot make a stronger
  blur. [Microsoft's Acrylic guidance](https://learn.microsoft.com/en-us/windows/apps/design/style/acrylic)
  also favours temporary surfaces and separates tint from the background effect.
- Keep the shadow outside the silhouette. Paint a restrained edge or sheen before sharp labels,
  icons and focus indicators. Recheck contrast at the brightest part of the sheen. A bright
  strip crossing text can undo the benefit of a darker base. Leave noise off for the first test.
- If motion behind the panel competes with reading, increase the local backing or use the solid
  style. Keep the colour stable while another window moves. Do not infer desktop colours from
  the app's own transparent pixels.

## Runner integration

[Runner.init](../../src/run/root.zig#L183) inherits the [XRGB default](../../src/surface/surface.zig#L96).
[Runner.handle](../../src/run/root.zig#L203) updates the display but discards its event.
[Runner.update and build](../../src/run/root.zig#L232) replay with the theme background and forward
pixel damage. Neither submits a blur region. The [controls example](../../examples/controls/main.zig#L61)
uses “Blur behind” to demonstrate a toggle. It changes application state and a save counter.

**Reproduction.** In the scripted runner with blur advertised, copy the dark theme, give its
background alpha 0.6 and have the view append a single 100 × 100 blur command at the origin.
After a present and sync the list contained one command, the effect ID was zero and the fake
recorded no region. Pixel (2, 2) was opaque `0xFF101216`. [XRGB clear](../../src/draw/canvas.zig#L1946)
retains the premultiplied RGB and forces alpha to 255. Changing only a theme alpha can therefore
make an ordinary window look darker.

### Smallest useful integration

1. First implement the policy in a low-level example using an ARGB toplevel. Demonstrate one
   live switch, a real secondary label, a plain button and a resize. Show whether the compositor
   advertises blur. Keep the existing controls example's state tests independent.
2. Once the policy works, expose an opt-in window setting in [run.Options](../../src/run/root.zig#L42).
   Choose the ARGB format before creating the window if glass may be toggled. Keep it through
   fallback and draw an opaque backing there. XRGB remains the default for ordinary windows.
3. Resolve the material before building content. A whole-window tint can be the initial clear.
   For a shaped panel clear to transparent and paint the tint only inside the shape. An opaque
   theme clear underneath a translucent box hides the desktop. Expose the resolved foreground
   colours to the view. Trigger repaint on capability and preference changes even when idle.
4. Extract regions from the final list after the runner's rebuild loop. Track effect changes
   separately from pixel damage. Cache only the last successfully submitted state per surface.
   Do not rescan every frame for apps that never opted in. A moving desktop alone does not
   require a ZUI animation timer.

**Cost checks.** XRGB8888 and ARGB8888 both use four bytes per pixel. The compositor can still
spend extra time sampling and combining translucent surfaces. Compare opaque, translucent without
blur and translucent with blur at the same panel size, both idle and over scrolling content.
Count app redraws, bytes queued, allocations after warmup, app memory, compositor frame time
and missed frames separately. Check a small panel and a maximized window at 1× and 2×.
A draw-only benchmark omits the compositor's work.

If a future app really needs to blur its own earlier drawing, treat that as a new filter operation.
Snapshot only the padded source area before painting the panel or its shadow. Blur premultiplied
colour and alpha together, then clip the result to the visible panel. Invalidate when nearby source
pixels in the filter's reach change, even outside the panel. This breaks the current
[local repaint assumption](../../src/draw/replay.zig#L1) and needs tests across dirty rectangles,
worker strips and reused buffers. Keep it out of the initial desktop implementation.

## Glow and shadow blur

[blurAlpha](../../src/draw/dither.zig#L306) extracts alpha into a byte mask and uses three horizontal
and vertical pairs of running box sums. Outside pixels are clear. The caller provides two byte
planes in addition to the source. [The existing test](../../src/draw/dither.zig#L526) uses a 5 × 5
opaque block at sigma 2. I also tested a single opaque pixel at the centre of a 129 × 129
transparent image.

| Requested sigma in device pixels | Centre alpha | Sum of output alpha |
|---|---:|---:|
| 0 | 255 | 255 |
| 0.01, 0.5, 1 and 1.9 | 17 | 249 |
| 2 | 6 | 244 |
| 6 | 2 | 338 |
| 12 | 0 | 0 |

Every positive sigma selects a box radius of at least one. Three radius-one boxes have a combined
per-axis sigma of √2 before quantization. Near zero the jump is visible in principle. The byte
rounding at every pass also affects faint marks. At sigma 12 even an ideal normalized Gaussian
can put every sample below half a byte for a single pixel. Do not require exact preservation of
such a point in an 8-bit output.

- For animated glows, test a thin stem, a glyph dot and a full label at quarter-pixel sigma steps.
  Compare against a high-precision reference rounded only at the end. Try fractional box weights
  or a small separable kernel near zero. Measure before widening intermediate storage.
- Define behaviour for non-finite and huge sigma before converting to integers. Guard dimension
  products, box width and running-sum arithmetic. Give the mask enough transparent padding for
  the actual support, three radii per side for the current equal boxes. Cache unchanged masks
  by source, scale and kernel when profiling supports it.
- [Shadow.blur](../../src/draw/canvas.zig#L241) uses a different convention. A value of 12 means
  a nominal sigma of 6 logical pixels, scaled for the device.
  [CPU](../../src/draw/canvas.zig#L973) and
  [GPU](../../src/gpu/maker.zig#L262) soften the box independently of desktop blur. The
  [shadow review](research-2026-12-24-shadows.md) covers the moving translucent edge and cutout.
  Retest that edge with the proposed glass fill. Increasing desktop blur cannot remove a dark
  line already present in the app's buffer.

## Before calling the feature ready

- **Scripted compositor** — assert the committed region, the actual ARGB pixels and the opaque
  hint together. Extend [the fake](../../src/surface/testing.zig#L154) to retain opaque state and
  enough region detail for exact coverage checks. It currently exposes only the first blur
  rectangle and count. Include missing manager, manager with no capability, on → off → on,
  explicit user disable, first configure at a different size, failed send and surface recreation.
- **Drawing tests** — compare exact visible coverage for nested clips, empty output, two disjoint
  shapes, capacity boundaries, rounded corners and changing margins. Verify metadata-only updates
  commit once. Verify stable idle frames do nothing. Keep the existing opaque runner tests green.
- **Appearance** — exercise enabled, hovered, pressed and focused controls in both themes.
  Test pure white and black, high-frequency text, saturated colour and moving content. Inspect
  corners and the shadow rim at 100%, 125%, 150% and 200%. Repeat without blur.
- **Real desktop** — verify at least one blur-capable compositor and a no-blur configuration.
  The registry check, app-buffer probes and scripted tests here did not capture a composited
  desktop, measure a real blur kernel or establish GPU cost. Record the compositor version and
  settings alongside any screenshots or timing claims.
