# Drawing

zui draws on the CPU into the shared-memory buffer the compositor shows. The UI layer never
touches pixels. It writes a **draw list**; the canvas reads the list and paints. A GPU painter
reads the same list; it is [an experiment](gpu.md), and no app uses it yet.

## Colours

`zui.draw.Color` is straight (not premultiplied) RGBA in floats, 0 to 1. Build one with
`Color.hex(0x3d7eff)`, `Color.hexAlpha(0x000000, 0.4)` or `Color.rgba(r, g, b, a)`. Change it
with `fade`, `withAlpha`, `mix`, `brighter` and `darker`.

- **To let something go away use `fade`.** It only gets more see-through. `mix` with `.transparent` darkens it on the way,
  because that is a clear black: half of the way from red is a dark red.
- **To know what is seen** of a see-through colour, lay it on what is under it: `color.on(behind)`. `contrast` and
  `Border.on` need that, as they take colours for opaque.
- **Fade a whole panel as one picture** (`List.image` with an opacity). Fading its background and its words each by itself
  shows one through the other.

Every colour is meant as sRGB, the usual one for screens, and so are pictures you hand in: zui knows no colour profiles.
Convert a picture with another profile, such as a phone's Display P3, before you draw it. What a particular monitor makes
of sRGB is the compositor's business; never bend your colours to one monitor.

Pixels in the buffer are **premultiplied**: each channel is already multiplied by alpha. This
is what Wayland expects for `ARGB8888`, and it makes blending one multiply per channel.
`zui.draw.Premul` is a premultiplied pixel. The multiply by alpha is rounded exactly (`mul255`),
so a part drawn again gives the same pixels as the whole.

## Two formats

| Format | Use | Alpha |
|---|---|---|
| `xrgb8888` | an opaque window; a see-through background is painted solid | ignored; zui writes `0xff` |
| `argb8888` | a see-through window (glass, a shadow outside the window) | premultiplied |

## The draw list

`zui.draw.List` is plain data: a list of commands and the bytes they refer to. It holds only
what can be drawn:

- **box**: a rectangle with a radius, a corner exponent, a fill, a border and an optional shadow
- **gradient**: a linear gradient in a rounded box, up to four stops, [without stripes](#gradients)
- **text**: a run of UTF-8 text with a face, size and colour (see [Text](text.md))
- **image**: premultiplied pixels in a rounded box, scaled when their size differs (see [Sharpness](#sharp-pictures-symbols-and-edges))
- **path**: an icon or other shape, filled or stroked, with real [curves](#curves), as sharp as you ask
- **dither**: light drawn as dots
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

## Dots

A box lies on whole pixels, and so does a round button: that keeps its edges and its label sharp. A dot is different. It
marks a place, and moved to whole pixels it is up to half a pixel off; two of them around one point don't sit in each
other's middle. `List.circle` draws a dot exactly where it is:

```zig
// A mark on a graph: a white dot with a coloured one in its middle.
try list.circle(20.5, 20.4, 5, .white);
try list.circle(20.5, 20.4, 3.2, .hex(0x3060ff));
```

A small one takes under 1 µs, a box of that size less than half of that. For a large disc or a button, use a `box`.

## Curves

A shape is as smooth as the curve you give it. A circle cut into 24 lines looks round at 24 pixels, and at 240 you see
its corners. So give zui the curve, not the lines:

<!-- snippet: src/draw/tests.zig#curves -->
```zig
// A magnifying glass, as its SVG file has it. As smooth at 400 pixels as at 24.
try l.svg(at, .{ 24, 24 }, "M4 11a7 7 0 1 0 14 0a7 7 0 1 0-14 0M16 16l5 5", .{ .stroke = .white, .stroke_width = 1.5 });
// The same from code.
var pen = l.pen(at, .{ 24, 24 });
pen.circle(.{ 11, 11 }, .{ 7, 7 });
pen.moveTo(.{ 16, 16 });
pen.lineTo(.{ 21, 21 });
try pen.finish(.{ .stroke = .white, .stroke_width = 1.5 });
```

`List.svg` takes what stands in `<path d="…">`, every command of SVG 1.1. Curves are cut for the size they are drawn
at, to within a hundredth of a logical pixel. `draw.svgOk` checks the text while compiling. `List.path` still takes
lines, for what is made of lines, such as a chart.

**When a picture gets bigger**, as when someone zooms in, there are two cases. An icon given as `svg` or with `pen` is
drawn anew and stays crisp. A picture made of pixels has only the detail it was saved with: `draw.Fitted` enlarges it
as sharply as can be, but a 24 px picture at 240 px stays soft. Give the biggest one you have. When the desktop itself
zooms (KWin's Zoom effect), it enlarges the finished window, and no app can add detail to that.

**The edge of a shape** lies across pixels, and each gets as much of the colour as the shape covers of it. The canvas
works that area out from how far the edge is, which way it runs and how much it bends there. Most toolkits go by the
distance alone, as zui did before 2026-12-24. That is too hard an edge wherever it slants: small stairs, which zooming in
shows. Against the true area, in steps of 256:

| | By distance alone | Now |
|---|---:|---:|
| Round corners, 6 to 24 px: on average | 1 to 4 | under 0.5 |
| Round corners, 6 to 24 px: at most | 3 to 13 | 1 |
| A 2 px line, round ends included: on average | 6 | 1 |
| A 2 px dot: on average | 10 | 2 |

Lines thinner than a pixel are as light as they are thin, however they run.

## Contrast

A screen's numbers aren't light: 128 gives off about a fifth of the light of 255. An edge pixel that white covers by half
should give half the light, but halfway between the numbers is much too dark. So white words on a dark window come out
too thin, and black ones on a light window too bold. `Canvas.tone` corrects as much of that as you like at the edges of
letters, symbols, round corners and pictures, by the colour under each pixel:

| `Tone` | Default | |
|---|---:|---|
| `light` | 0.3 | lighter ink than what is under it; 0 mixes the numbers, 1 the light |
| `dark` | 0 | darker ink; up from 0 it gets thinner |

The default is close to what Chromium shows on Linux: light words are 5 to 11% bolder than there, dark ones 3%
lighter. At 0.8 light words are as bold as the font means them, a fifth bolder than anyone is used to. `Tone.plain`
mixes the numbers everywhere. With `zui.run`, set `Options.tone`. Fills, shadows and gradients are always mixed as
numbers, as the compositor does behind a see-through window. Where the window is see-through, the edge bends less, and
not at all where nothing is under it.

## Sharp pictures, symbols and edges

Three things look soft unless they are drawn for the pixels they land on. For each there is a number from 0
(faint or soft) to 1 (sharp).

<!-- snippet: src/draw/tests.zig#sharp -->
```zig
const flat = Color.hex(0x20222c);
// Lit from above, and faint: 0.2 of the way to a line anyone can point at.
try l.box(card, .{ .radius = 10, .fill = flat, .border = .lit(flat, 0.2) }, null);
// The icon as big as it is on this screen, made once and kept.
const at: Rect = .{ .x = card.x + 8, .y = card.y + 8, .w = 24, .h = 24 };
const size = at.snap(scale);
try l.image(.{ .rect = at, .image = fitted.get(icon, size.width(), size.height()) });
// A symbol on whole pixels.
try l.path(.{ .x = card.x + 44, .y = card.y + 12, .w = 16, .h = 16 }, .{ 24, 24 }, &.{&line}, .{ .stroke = .white, .stroke_width = 1.2, .sharp = 1 });
```

**A box's edge.** `Border.on(fill, strength)` is a line one device pixel wide, lighter than a dark fill and darker
than a light one. Its contrast with the fill is 3 to the power of `strength`, at least, in the pixels as
they are drawn:

| Strength | Contrast | For |
|---:|---:|---|
| 0.1 | 1.1 : 1 | hardly there |
| 0.2 | 1.25 : 1 | a card: you see where it ends, not that it has a line |
| 0.5 | 1.7 : 1 | a menu, a field |
| 1 | 3 : 1 | a control nobody may miss (WCAG 1.4.11) |

That holds for an opaque fill. A see-through one lets through what is behind it, and the edge has to stand out from both
together: give `.on(fill.on(behind), 1)`. On a fill of 0.88 over a desktop nobody knows, 3 : 1 can come out as 2.7 : 1, so
a control that must be found there gets a solid fill.

`Border.lit` is the same with the light from above: strongest along the top of a dark box and along the bottom of a
light one, half as strong at the other end. Use it for what is raised, not as the only sign of where a control
is. Both lie over the box's fill (`Border.over`), so they
look the same on any wallpaper. A border with only a `width` and a see-through `color` lies beside the fill, and
shows what is behind the box. For a line of your own, `Border.hairline` is the width of one device pixel, and `bottom`
is a second colour to run to.

**A symbol.** At 1.25× the lines of a 16 px symbol fall between pixels, and each is drawn as two grey ones.
`PathStyle.sharp` moves its upright and level lines, and a circle's four outermost points, onto the pixels, and all
between them along. At 0.5 the lines keep their thickness; at 1 that is a whole number of pixels too, which is as clear
as it gets, and a little lighter or bolder at 1.25× and 1.5×. Slanted lines and curves stay smooth. Keep 0 for what
moves. With a `Canvas` of your own, call `symbol`. Where lines cross or meet at a corner, a pixel gets what they cover
together, by how their edges lie to each other.

**A picture.** Drawn smaller than it is, every pixel is the mean of all it covers, so nothing thin goes missing and no
edge is jagged. That reads the whole picture, so `zui.run` keeps what came out and copies it from the second redraw on,
if `Image.id` isn't 0 (up to 8 MB; `draw.Smaller`). Change the `id` whenever the pixels change. With a `Canvas` of your
own, give `replay` one: `.smaller = &smaller`.

`draw.Fitted` makes a picture once, sharper, and keeps it while it is shown; `Fitted.sharp` says how sharp. Call `begin`
before each build and ask for the size of `rect.snap(scale)`. What a build didn't ask for goes at the next `begin`, or at
once with `trim`, after the frame is drawn. `draw.resize.resize` does one picture without keeping it. When an icon theme has the size you need, take that file.

On one core of an i5-12400F (ReleaseFast, 2026-12-24, the best of several runs):

| | Time |
|---|---:|
| 512 px icon drawn 48 px, each time | 0.11 ms |
| The same kept by `Smaller` (ReleaseSafe) | 0.001 ms |
| The same made once by `resize` | 0.50 ms |
| 4000 × 3000 photo drawn 1200 × 900, each time | 16 ms |
| The same made once by `resize` | 34 ms |
| 400 × 300 card with a plain border, `on`, `lit` | 23, 23, 31 µs |

## Shadows

A shadow is a blurred copy of the box's shape. zui works it out with a formula, not by
blurring pixels, so a big shadow costs about the same as a small one. The blur is CSS's: a blur
of 16 gives a Gaussian with σ = 8. The shadow is left out under the box itself, like CSS, so a
see-through box shows what is behind it, not its own shadow. A pixel whose share of the shadow
rounds to nothing is not touched at all.

- **It belongs to the box as drawn.** At rest a box lies on whole pixels, and its shadow is thrown from there, as in
  Chromium. So cards of one size have one shadow at any scale, and it is worked out once.
- **It meets the box without a seam.** A pixel at the box's edge is partly the box's. `Canvas.shadowOf` knows how solid
  the box is (in thirds) and puts there what will look right once the box is over it: all of the shadow beside a solid
  card, only the free part's beside clear glass. `Canvas.shadow` knows no box, and does the latter.
- **Spread** keeps a square corner square, and makes a small radius grow less than the shadow, as CSS says.
- A shadow with no blur, spread or offset lies under its box, and isn't painted.

Against a truth worked out at 64 points in each pixel, a box at rest with its shadow is at most 14 of 255 off, where a
hard shadow meets glass, and mostly under 5. Before 2026-12-24 it was up to 89, and a see-through box that moved had its
shadow showing along its edges.

## Damage

Redrawing a whole window every frame wastes power. zui redraws only what changed.

You start each element with `list.element(key)`, where the key is the element's id. At the end
of the frame, `Damage.changes` compares each element with last frame's element of the same
key. It follows four rules:

1. **A changed element** damages its old and new paint rectangles.
2. **A removed element** damages its old rectangle, shadow included.
3. **A new element** damages its new rectangle.
4. **Two unchanged elements that swap paint order** damage the part where they overlap, because
   that is where the one on top changed. Raising a panel without moving it redraws only where
   it covers something new.

A change of scale or size, or a call to `invalidate`, damages everything.

The compositor may give back an older buffer. `BufferAge` keeps, for each of up to four buffers,
the damage that buffer has missed since it was last drawn, however many frames ago that was. So
each buffer is told what it is missing. Then `replay` clears each dirty rectangle and draws only
the commands that touch it. When the first command is an opaque rectangular gradient covering
that rectangle, its pixels replace the clear.

The damage is a `Region` of up to 64 rectangles that never overlap. Two that do are joined, or cut
apart when the join would take in more than 32,768 pixels that neither covers. Past 64, the two whose
join adds least area merge. So 64 small changes spread over a 2880×1800 frame redraw 40,724
pixels in 0.82 ms, against about 25 ms for the whole frame. v0.0.1 kept 16 and folded each newcomer
into its nearest rectangle; the joins snowballed to 87% of the frame and 20.9 ms (ReleaseSafe,
zui-stress `draw.frame.partial.64`). `replay` walks the list once per rectangle, but works out
where each command lands only once, for lists of up to 2,048 commands.

<!-- snippet: src/draw/tests.zig#frame -->
```zig
try scene(&l, v); // build this frame's list: l.reset(), l.element(key), l.box(...)
const changed = try d.changes(&l, s, w, h); // what changed since the last frame
age.frame(&changed.todo);
const i = n % 2; // the buffer the compositor gave back
const todo = age.take(i, w, h); // what that buffer is missing
var c: Canvas = .init(&bufs[i], w, h, .argb8888, s);
if (todo.move) |m| shift.movePixels(&bufs[i], w, m); // what only scrolled
replay_mod.replay(&c, &l, todo.redraw.items(), .{});
```

### Scrolling

When a list scrolls, most of its pixels only go up or down. `Damage.changes` finds that by itself:
it says which area moves and by how much (`Todo.move`), and what is left to draw (`Todo.redraw`):
the rows that came in, what changed, and what stood still over the list, such as its scroll bar.
`movePixels` moves the pixels in the buffer. In the example above, `todo` holds both.

`zui.run` does this. With a window of your own, one line does:
`surface.damageChange(&out.change, .{})` instead of `damageRegion(&out.damage)`. What you paint onto
a frame after the replay would move along with the list. For the window's round corners and outline,
pass `chrome.edges(&window)` instead of `.{}`. If you paint anything else there, keep `damageRegion`.

**Scroll by whole device pixels.** Then every line moves by as many, and all of them can be moved.
By 84.33 pixels, some lines move 84 and others 85, and those are drawn again. Round where the list
is, not where each line is: `scale.snap(at) / scale.factor()`.

Folio, a page of text at 1920 × 1080 with 7 ms between scrolls (i5-12400F, ReleaseSafe,
2026-12-23), from the wheel's turn to the finished pixels:

| | Median | 95% are under | Pixels drawn |
|---|---:|---:|---:|
| Drawn again | 4.6 ms | 5.1 ms | 1.87 million |
| Moved | 2.7 ms | 3.1 ms | 0.31 million |

A page full of text gains the most. Rows of plain boxes are quick to draw anyway: Watchtower's table
draws 12% of the window instead of 42%, in about the same time.

- Gradients and dithered light are drawn again, as their pattern stays on the screen.
- A change of less than 65,536 pixels isn't looked at (`Damage.least_move`): drawing it is as quick.
- If moving would save less than a fifth, everything is drawn as before.

Partial redraws give the very same pixels as a full redraw. Each pixel's value depends only on
the command, never on the clip, and the tests check this byte for byte.

## Goldens

`tests/golden/` holds PNG pictures of boxes, borders, shadows, see-through glass, icons and text,
each at 1×, 1.5× and 2×. `zig build test-draw` and `zig build test-text` compare against them,
allowing a difference of 2 in any channel. When a change to the canvas is meant to change the
pictures, run the tests with `-Dupdate-goldens=true`, then look at every changed PNG before you
keep it. A failed comparison saves the new picture in `.zig-cache/golden-actual/`.

## Gradients

A screen has 256 steps per channel. A gentle gradient has fewer steps than it has rows, and
rounding each pixel to the nearest one shows stripes: 63 to 111 rows of one colour on a dark or
light 1440p window. So the canvas adds a different part of a step to each pixel before it rounds
down, by the pixel's place in a fixed 8 × 8 pattern (Bayer's order). The eye sees the colour in
between, no pixel is more than one step off, and a colour that is a whole step stays exactly that
colour. The pattern belongs to the screen, not to the gradient, so it stands still, and a partial
redraw gives the same pixels as a whole one.

It costs nothing. Over a whole 2560 × 1440 window (one core of an i5-12400F, ReleaseSafe,
2026-12-23, median):

| Gradient | Before | Now |
|---|---:|---:|
| Straight, dark or light | 2.2 to 2.4 ms | 2.0 ms |
| Slanted, dark | 3.2 ms | 3.2 ms |
| Slanted, strong colours | 8.7 to 8.9 ms | 3.2 ms |
| Slanted, see-through | 11.2 ms | 3.6 ms |

## The Glow look

`zui.draw.glow` holds the colours our own apps share, so that they look like one family. Use it if yours
should look like them; nothing in zui depends on it.

`glow.colors(is_dark)` gives the dark or the light set: cool greys, one blue, and one orange
(`hot`) for what is chosen. A chosen row has `sel` behind it and a 2 px line of `hot` in front.

All its colours for letters read at 4.5:1 or better on all four surfaces (`bg`, `flat`, `elev`, `pop`), and there under
the pointer (`fade`) and when chosen (`sel`). Lay one of the two over a surface, not both: a chosen row stays as it is
under the pointer.

Colour alone doesn't say everything here:

- **Chosen** is hardly lighter than the rest (1.1 : 1). The line of `hot` tells it, so never leave that out.
- **Good and bad** are equally light. Without the colour, on a grey picture or for one man in twelve, they are the same: put a
  tick, a cross or a word with them.
- **A menu (`pop`) over a card (`flat`)** has the same colour as the card. It needs an edge or a shadow.

`glow.with(is_dark, accent)` gives the same set in a desktop's own colours: `hot`, the letters on it, `cool`
and `sel` change, the greys never do. RyOS tells our apps its colours
([`dbus.look`](dbus.md#looking-like-the-desktop-whichever-it-is)); `glow.Accent.from` takes them as they come, and
`Picture.accent` paints the light in them. A desktop that has none gives null: then `orelse glow.softBlue(is_dark)` is the
soft blue RyOS begins with, without the yellow beside it.

`glow.Painter` paints the light: blue with orange low in it, breaking into fine grain.

<!-- snippet: src/draw/tests.zig#glow -->
```zig
const c = glow.colors(true);
canvas.fillRect(pane.snap(canvas.scale), c.bg);
const size = 0.5;
const box = (Rect{ .x = pane.x, .y = pane.bottom() - glow.Picture.tall * size, .w = pane.w, .h = glow.Picture.tall * size }).snapped(canvas.scale);
const across = box.snap(canvas.scale);
// Does nothing when this picture is painted already.
try painter.want(.{ .width = across.width(), .height = across.height(), .scale = canvas.scale.factor(), .dark = true, .size = size });
canvas.image(box, 0, 2, painter.image(), 1);
```

- It lies along the picture's bottom, highest at the right, and is clear above, so it can go over any colour. It
  stands still at the right edge when the window gets wider.
- It is painted once, and again only when the picture asked for is another one. At 160 × 116 logical
  pixels that takes well under a millisecond.
- `Picture.size` makes the shape smaller; the grain stays as fine. A picture `Picture.tall * size`
  logical pixels high holds all of it. In a pane less high than that, clip it to the pane.
- Don't put words on it. What has to lie there gets a solid plate, as Tally's keys have.

## Gliding

At rest, box edges and text baselines sit on whole device pixels: that is what keeps them sharp.
Something that eases to a stop moves less than a pixel a frame, though. On whole pixels a card that
slides 8 px in 0.3 s stands still in 29 of 43 frames at 144 Hz, and its text and its edge jump at
different times.

So while something animates, [`draw.Glide`](../../src/draw/glide.zig) compares each frame with the
one before and marks the text, and the boxes with round corners or a border, that moved by a part
of a pixel. Those are drawn where they are: an edge covers a part of its pixels, and each row of a
letter is shared between two rows. They are a little softer while they move and sharp in the frame
that ends the movement. `Ui` does this by itself; `Ui.Options.glide = false` turns it off.

- A list that scrolls by whole device pixels stays sharp, and so does a jump of more than 24.
- Square plain boxes never glide: panes that touch would let a line through between them. Nor do
  pictures and gradients. Paths always were drawn where they are.
- Its shadow glides with it, and rests when it does.
- A dot is always where it is, moving or not ([Dots](#dots)).
- A gliding button of 90 × 32 costs 4 to 5 µs instead of 1 to 2, a whole 1440p list that glides 0.1 ms more.

## What the canvas doesn't do

- Fills, shadows and gradients are mixed as numbers, not as light; only edges are corrected ([Contrast](#contrast)).
- A `Canvas` is drawn on by one thread at a time. `draw.replay` can share a large repaint between
  threads ([below](#several-threads)).
- A full redraw still paints the whole buffer. Accurate damage keeps small updates cheap.

## Speed

The hot loops work on several pixels at once with Zig's `@Vector`: 8 at a time with AVX2, 4 with
SSE2 or ARM NEON. Zig picks the width at build time with `std.simd.suggestVectorLength`.
Targets where Zig recommends 16 pixels use that wider path too. The loops cover solid fills,
blending one colour over a span, images, glyph masks, path masks, shadows and the middle of
gradients. No CPU extension is required beyond the chosen build target.

For solid fills, inspecting the ReleaseSafe binaries built with Zig 0.17.1 showed four
pixels per store on baseline x86-64 and ARM64 Android, eight on the i5-12400F and sixteen
on the Zen 5 target (`-Dcpu=znver5`). The last build emits AVX-512 instructions. Only the
baseline and native x86-64 builds were timed here.

The vector code gives exactly the bytes the plain code gives: the same integer arithmetic, and
the same float operations in the same order. The tests check this pixel for pixel against the
plain versions, on random boxes, scales, clips, stops and shadows, in both formats, and the draw
and text tests also run on ARM64 under qemu.

Rounded boxes are drawn in spans. On each row, the part that is surely inside the shape needs no
distance to the edge. A box fills it in one go, a gradient takes a vector at a time, and a
shadow skips what the box covers. A shadow pixel a whole pixel clear of its box skips the box's
corner maths too. A shadow's pixels are worked out a vector at a time, with an error function that only
multiplies and divides once: the shadow of a box that moves or grows can't be kept, and one pixel at a
time it was three quarters of such a frame. On a box's top and bottom edges, every pixel between the corners is the same
distance from the edge, so it gets one colour, worked out once and blended as a span. A box between
two pixels (one that moves) has no corner worth keeping, so its edges are worked out each time, a
vector at a time. The fifth root in that formula is a guess from the bits of the number and two
steps of Halley's; `pow` was most of what a corner took.

Between two stops a gradient's colour is a start and a slope per channel, worked out once, and its
pixels are made eight at a time. A row of a straight gradient repeats the same eight pixels.

By default canvases share a `draw.canvas.PaintCache`. It stores up to 16 corners, of any radius
up to 32 device pixels and any exponent, at most 2 KiB each, 24 shadow masks and two big ones, such as
a panel's at 200%; a new one takes the place of the one drawn longest ago.
Only one copy of a repeated middle row or column is stored. The masks hold coverage, so a button
can change colour without rebuilding the mask. The cache reserves about 4 MiB of address space in
static storage and allocates nothing per frame. Only what is used costs memory: about 8 KiB for a
card's shadow. A box that fades in goes through four masks. A canvas draws directly if the cache is busy. Set
`canvas.cache = null` to turn it off or point the field at a private cache initialised with `.{}`.

Small redraws reuse shadow masks that are already available. A small clip alone won't cause
the renderer to build a mask. A first opaque, square-cornered box with no border or shadow
can replace the clear when it covers the dirty rectangle.

For dirty areas of at least 4,194,304 pixels, replay can finish a strip at a time so the
background stays in the CPU cache while painting over it. Each strip keeps the same command
order and clip stack. This is limited to short lists of boxes, gradients and clips with warm
shadow masks. A list with text, images or paths always takes the usual single pass, so a custom
text renderer sees the same calls. The strips need no extra buffer.

### Letters and pictures

A letter is about one vector step wide and a bit. Its rows are blended in whole steps; the pixels
past its right edge have a coverage of 0 and stay as they are. A picture that is scaled, faded or
round has the pixels of its straight middle worked out four at a time, and the places each column
reads from only once. Both give the bytes the pixel-by-pixel code gives, and the tests compare
them. On 2026-12-22, one core of an i5-12400F: 200 lines of text went from 6.0 to 1.0 ms, a
picture scaled to 625 × 469 pixels from 10.2 to 1.0, and one at its own size with round corners
from 5.1 to 0.29.

### Several threads

A repaint of 524,288 pixels or more (900 × 600) can be shared: give `draw.replay` the option
`.helpers = .of(&crew)`, where `crew` is a `zui.os.Crew` that lives as long as the window. The
picture is cut into strips and up to three threads paint them, the calling one included. The
pixels are the same with and without.

**Measure before you use it.** `zui.run` doesn't, and no app of ours does. It helps when large
repaints follow each other with hardly a pause. At a screen's own pace the processor slows down
between frames, the threads gain little, and more frames come late. A whole
2560 × 1440 window of cards and text at 144 frames a second, with a video playing beside it
(i5-12400F, ReleaseSafe, 2026-12-23, the range over several runs):

| | Median | Median at 4/3 scale | Frames over 5 ms |
|---|---:|---:|---:|
| zui before 2026-12-22 | 4.8 to 5.4 ms | 12.1 to 12.7 ms | |
| One thread | 3.3 to 3.5 ms | 3.2 to 3.6 ms | 3 to 11% |
| Three threads | 3.0 to 3.2 ms | 3.3 to 3.8 ms | 14 to 26% |

With only 1 ms between frames, three threads took 1.2 ms instead of 2.7.

- **Small updates don't use it**, and most are small: damage keeps a hover or a blinking caret to
  a few thousand pixels.
- **The threads come and go.** The first large repaint starts them. They sleep between frames and
  end after a second without work.
- **While they work, nothing is remembered.** They look letters and shadows up and add none. When
  one is missing, all of the area is painted again on the calling thread, which adds it.
- A text renderer of your own is called from several threads only if it has `drawKnown`. Without
  it, a list with text is painted on one thread.

### Frame times

At 144 Hz a frame lasts 6.94 ms. Run `zig build bench-canvas -Doptimize=ReleaseSafe` to
measure the CPU cost of drawing a solid background with 20 shadowed cards and translucent
buttons. The benchmark also measures a clear alone and a small update to the same scene.
It times drawing into memory. Layout, the compositor and the display are outside the timer.

On 2026-12-13, both builds ran on the same i5-12400F core with Zig 0.17.1. Each build ran
four times in alternating order, with 12 warm-up frames and 120 timed frames per run.
Times below are the median of the four run medians. The counts include all timed frames.
The output hashes matched across both builds and both CPU targets.

| Scene | Before | After | Before over 6.94 ms | After over 6.94 ms |
|---|---:|---:|---:|---:|
| 1920×1080 cards | 1.739 ms | 1.085 ms | 0/480 | 0/480 |
| 3840×2160 cards | 9.038 ms | 5.475 ms | 480/480 | 21/480 |
| 3840×2160 small update | 0.042 ms | 0.028 ms | 0/480 | 0/480 |
| 3840×2160 clear alone | 1.994 ms | 2.097 ms | 0/480 | 0/480 |
| 3840×2160 cards, `-Dcpu=baseline` | 10.672 ms | 6.356 ms | 480/480 | 12/480 |

The clear alone varied across runs. Explicit vector stores helped at 1080p but slowed the
4K clear in repeated trials. Large clears retain the original `@memset` loop. A lower
median for the cards does not guarantee 144 frames per second.

### Earlier settings and glass measurements

These are CPU times for replaying a different set of draw lists on one
i5-12400F core in ReleaseSafe, in device pixels. Each run warmed up for 10 frames and timed
120 more. The before and after builds produced identical final pixel buffers for these scenes.

| Scene | Previous median | New median | New 95th percentile | Frames over 6.94 ms |
|---|---:|---:|---:|---:|
| Glass, gradient and 20 shadowed cards, 1920×1200 at 1.5× | 16.74 ms | 2.44 ms | 2.60 ms | 0/120 |
| Settings, 1920×1200 at 1× | 10.72 ms | 2.66 ms | 2.84 ms | 0/120 |
| Settings, 2880×1800 at 1.5× | 24.38 ms | 5.54 ms | 6.18 ms | 1/120 |
| Settings, 3840×2160 at 2× | 40.33 ms | 9.13 ms | 10.43 ms | 120/120 |

These timings exclude layout and the compositor. The first frame can also cost more while
the caches fill. At 4K in particular, use damage to redraw just what changed. See the
[counter benchmark](ui.md#measuring-frame-pacing) for a window paced by a real compositor.
