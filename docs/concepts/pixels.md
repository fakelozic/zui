# Pixels

zui works in two kinds of pixel. This page says what they are, how one becomes the other, and
why edges are snapped.

## Logical and device pixels

- **Logical pixels** are what you lay out in. A 14 px label is 14 logical pixels tall on every
  screen. All of `zui.draw.Rect`, font sizes, radii and shadow sizes are logical.
- **Device pixels** are the pixels in the buffer the compositor shows. `zui.draw.DeviceRect`
  holds whole device pixels, as corners (`x0, y0` to `x1, y1`, the end not included).

The scale joins them. Wayland's fractional-scale protocol sends it in 120ths, so zui keeps it
the same way: `zui.draw.Scale{ .per120 = 180 }` is 1.5×. Whole numbers stay exact, and so do
the common fractions (1.25×, 1.5×, 1.75×).

Many other scales are not exact as a float factor: 140 (7/6) is 1.1666666, a little under. So
nothing that rounds to whole device pixels multiplies by `scale.factor()`. It goes through
`scale.device(n)`, which works on the 120ths in 64 bits and is exact enough to round, floor or
ceil. A window's box at (0, 0), snapped, is then its buffer (`scale.bufferSize`) at every scale
the protocol can send, not one pixel short at some sizes, as it was at 7/6.

When a logical size times the scale ends half way through a device pixel (427 at 1.5× is
640.5), the buffer takes that pixel: 641 rows. The fractional-scale protocol says so ("rounded
halfway away from zero" for toplevels), the viewport shows all 641 at exactly 427 logical rows,
and the window's snapped box fills the last one. It is not an extra row to hide: KWin 6.8 puts a
region's edges on the device the same way, a half up (measured at 1.5×), so a blur or opaque
region that reaches the window's edge covers that row too. A region rule that counts a device
pixel only when its centre lies inside a logical pixel misses it, since its centre is exactly on
the edge (427).

| Need | Call |
|---|---|
| a logical length in device pixels | `scale.px(n)` |
| a logical coordinate in device pixels, to round yourself | `scale.device(n)` |
| a logical coordinate on the nearest device pixel edge | `scale.snap(n)` |
| whole device pixels back in logical pixels | `scale.fromDevice(d)` |
| the buffer size for a window | `scale.bufferSize(w, h)`, which rounds the way the protocol says |
| the device rectangle a box covers | `rect.snap(scale)` |
| every device pixel a blurry shape might touch | `rect.cover(scale, pad)` |

## Snapping

A box edge that lands half-way through a pixel looks soft: the pixel gets half the colour. At
1.5× a box at x = 3 has its edge at 4.5 device pixels, so this happens all the time.

zui snaps instead:

- **Box edges** round to the nearest device pixel (`Rect.snap`), a half to the right or down, as
  `bufferSize` rounds. A box is never less than one device pixel wide, so a hairline never
  disappears.
- **A 1 px border** is `scale.line(1)`: one device pixel at 1× and 1.25×, two at 1.5× and 2×.
  It is never zero.
- **Text baselines** round to a device pixel. Glyphs inside a line still sit on quarter pixels
  across, so spacing stays even.
- **Round corners are not snapped.** Curves are drawn with smooth edges at their true place; only the
  straight sides snap. A shadow is thrown from the box as it is drawn.

- **What moves glides** between pixels until it stops ([Gliding](drawing.md#gliding)).

The result is sharp borders and rules at every scale. The goldens in `tests/golden/` show each
scene at 1×, 1.5× and 2×; at 1.5× the border is two pixels with no grey fringe.

## Two places where logical pixels stay

- **Wayland regions** (input, opaque, blur) are in logical pixels. `draw.canvas.shapeRegion`
  turns a rounded box into region rectangles in logical units for this reason.
- **Damage** sent with `wl_surface.damage_buffer` is in device pixels. `zui.draw.Damage` gives
  device rectangles, ready to send.
