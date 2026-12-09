# Drawing

zui draws on the CPU into the shared-memory buffer the compositor shows. The UI layer never
touches pixels. It writes a **draw list**; the canvas reads the list and paints. A GPU painter
can read the same list later (phase 7).

## Colours

`zui.draw.Color` is straight (not premultiplied) RGBA in floats, 0 to 1. Build one with
`Color.hex(0x3d7eff)`, `Color.hexAlpha(0x000000, 0.4)` or `Color.rgba(r, g, b, a)`. Change it
with `fade`, `withAlpha`, `mix`, `brighter` and `darker`.

Pixels in the buffer are **premultiplied**: each channel is already multiplied by alpha. This
is what Wayland expects for `ARGB8888`, and it makes blending one multiply per channel.
`zui.draw.Premul` is a premultiplied pixel. The multiply by alpha is exact (`mul255`), so a
colour drawn twice over itself gives the same result as a full redraw.

## Two formats

| Format | Use | Alpha |
|---|---|---|
| `xrgb8888` | an opaque window | ignored; zui writes `0xff` |
| `argb8888` | a see-through window (glass, a shadow outside the window) | premultiplied |

## The draw list

`zui.draw.List` is plain data: a list of commands and the bytes they refer to. It holds only
what can be drawn:

- **box**: a rectangle with a radius, a corner exponent, a fill, a border and an optional shadow
- **gradient**: a linear gradient in a rounded box, up to four stops
- **text**: a run of UTF-8 text with a face, size and colour (see [Text](text.md))
- **image**: premultiplied pixels, scaled with bilinear filtering, in a rounded box
- **path**: an icon outline as polylines, filled or stroked
- **clip push and pop**: limit drawing to a rectangle
- **blur region**: where the compositor should blur behind a see-through window

The list keeps its memory between frames. `list.reset()` empties it but keeps the capacity, so
once a window has drawn its biggest frame, later frames allocate nothing. A test checks this
(frames 10 to 20 make no allocation).

## Corners

Boxes have **squircle** corners by default: a superellipse with exponent 5
(`draw.canvas.g2_exponent`). The curve leaves the straight side gently, so the corner looks
smooth rather than stuck on. Set `BoxStyle.exponent = draw.canvas.circle_exponent` (2) for a
plain round corner. Any value from 1 to 20 works.

## Shadows

A shadow is a blurred copy of the box's shape. zui works it out with a formula, not by
blurring pixels, so a big shadow costs about the same as a small one. The blur is CSS's: a blur
of 16 gives a Gaussian with σ = 8. The shadow is left out under the box itself, like CSS, so a
see-through box shows what is behind it, not its own shadow.

## Damage

Redrawing a whole window every frame wastes power. zui redraws only what changed.

You start each element with `list.element(key)`, where the key is the element's id. At the end
of the frame, `Damage.compute` compares each element with last frame's element of the same
key. It follows three rules:

1. **A changed element** damages its old and new paint rectangles.
2. **A removed element** damages its old rectangle, shadow included.
3. **A new element** damages its new rectangle.

A change of scale or size, or a call to `invalidate`, damages everything.

The compositor may give back an older buffer. `BufferAge` remembers the last four frames'
damage, so each buffer is told what it is missing. Then `replay` clears each dirty rectangle
and draws only the commands that touch it.

<!-- snippet: src/draw/tests.zig#frame -->
```zig
try scene(&l, v); // build this frame's list: l.reset(), l.element(key), l.box(...)
const changed = try d.compute(&l, s, w, h); // what changed since the last frame
age.frame(&changed);
const i = n % 2; // the buffer the compositor gave back
const todo = age.take(i, w, h); // what that buffer is missing
var c: Canvas = .init(&bufs[i], w, h, .argb8888, s);
replay_mod.replay(&c, &l, todo.items(), .{});
```

Partial redraws give the very same pixels as a full redraw. Each pixel's value depends only on
the command, never on the clip, and the tests check this byte for byte.

## Goldens

`tests/golden/` holds PNG pictures of boxes, borders, shadows, see-through glass, icons and text,
each at 1×, 1.5× and 2×. `zig build test-draw` and `zig build test-text` compare against them,
allowing a difference of 2 in any channel. When a change to the canvas is meant to change the
pictures, run the tests with `-Dupdate-goldens=true`, then look at every changed PNG before you
keep it. A failed comparison saves the new picture in `.zig-cache/golden-actual/`.

## What the canvas doesn't do

- No gamma-correct blending and no dithering: gradients may show bands on 8-bit screens.
- It is single-threaded. Paths and glyphs share one scratch buffer.
- Speed: a full 1920×1200 frame at 1.5× with twenty shadowed cards takes about 450 ms in
  ReleaseSafe on the development machine; a 100×40 dirty rectangle takes under 0.2 ms. Damage
  is what keeps frames fast, so keep it accurate.
