# Text

zui's default text tier reads TrueType fonts and draws them itself, in Zig, with no C library.
It is small and fast, and it is enough for most UI labels. This page says how it works and,
plainly, what it can't do.

## What it can't do

- **No complex scripts.** Arabic, Hebrew, Devanagari, Thai and others need shaping: letters
  change form and order. zui places one glyph per character, left to right. Text in these
  scripts will look wrong.
- **No emoji.** Colour fonts (COLR, CBDT, SVG) aren't read.
- **No font fallback.** A character missing from the font draws as the font's "missing" glyph.
  Nothing looks in other fonts.
- **No ligatures or other OpenType features**, apart from kerning.

These come with the HarfBuzz and fontconfig tier in phase 7. Until then, use the default tier
for Latin, Greek and Cyrillic UI text.

## Fonts and faces

`zui.text.Fonts` holds up to 16 faces. Each weight is its own face, loaded from its own file:
there is no synthetic bold. `fonts.byWeight(700)` picks the nearest face by the weight the font
file states.

The fonts are borrowed bytes; zui never copies them. A font can be embedded with `@embedFile`
or mapped from disk: `text.system.first(&text.system.sans)` maps the first of the usual sans
fonts (Inter, Noto Sans, DejaVu Sans) that parses, read-only and private, and gives its path for
the log. A font file must be a plain file of at most 16 MB. Keep the mapping as long as the
fonts use it; an app that falls back to an embedded face when none is found never fails here.

The tests use Inter Medium and Inter Bold (SIL Open Font License, see `THIRD_PARTY.md`).

## Measuring and fitting

| Need | Call |
|---|---|
| width of a string | `text.measure(&fonts, style, words)` |
| the part that fits a width, followed by "…" when cut, and its width | `text.fit(&fonts, style, words, max)` |
| lines that fit a width (the last one holds the rest) | `text.wrap(&fonts, style, words, max, lines)` |
| add a run to a draw list | `text.addText(&list, &fonts, style, x, top, color, words, max_width)` |
| draw a line now, on a canvas | `renderer.drawText(&canvas, style, x, top, color, words, max_width)` |

`drawText` draws exactly what `addText` and a replay draw (the same fit, the same "…"), for code
that paints straight into a frame without a draw list, as lull's window does. Both return the
width drawn.

`fit` returns the part it keeps and whether a "…" follows (`dots`). `width` is the kept part
alone and `total` the whole with its "…", exactly what `measure` gives for each, so a caller
needn't measure again. The "…" is measured kerned against the character before it, as it is
drawn: with Inter that is up to 2 px tighter, often room for one more character. Where even "…"
doesn't fit, nothing is drawn (`cut` but not `dots`, and an empty `text`), so a line never spills
past its width. `drawText` walks a line once when it has no width limit
(the pen that draws it measures it) and twice when it has one. A 42-character line of Inter at
15 px takes about 14 µs (78 µs before; ReleaseSafe). Most of that time used to be kerning: the
class and coverage tables are now searched by halves, as HarfBuzz does, since the OpenType spec
keeps their ranges in order.

Cuts are always on a UTF-8 character boundary. Bad UTF-8 never fails: each bad byte becomes
U+FFFD. A NaN width fits nothing, in `fit` and `wrap` alike.

`wrap` walks each line once, so its time grows with the text's length: 13 ms for 10,000
characters in 250 lines (ReleaseSafe, measured), where ryos's version, which measured the whole
rest for every line, took 784 ms. When negative spacing or kerning can make a line narrower as it
grows, it still measures the whole rest of the text for each line, as before.

`Style` holds the face, size, extra letter spacing and `tabular`.

## Tabular digits

With `tabular = true`, every digit takes the width of the widest digit and sits centred in it.
A clock or a counter then stays still as it ticks. zui does this by spacing, not with the
font's `tnum` feature, so it works with any font.

## Drawing

- **The rasteriser** is a port of font-rs: it finds each pixel's exact coverage from the
  outline's signed area. It also draws icon paths.
- **The glyph cache** (`text.GlyphCache`) grows to what is drawn, up to the sizes you choose
  (1 MB of glyphs and 16,384 slots by default), so its defaults cost a few kB for a few lines of
  text. Each glyph is drawn at four positions within a pixel, a quarter apart, so text placed at
  fractional positions keeps even spacing, and at its size rounded to 1/16 px, so close sizes
  share it. Its slot table doubles when three quarters full: 960 glyphs (240 characters at four
  offsets) stay found, 3 µs a pass, where a fixed 1024-slot table missed every one (4.2 ms). Only
  when it is full at its most does it start again, and text bigger than that then misses every
  frame: raise `max_slots` and `bytes` for it. Once a window has drawn its text, later frames
  allocate nothing.
- **Baselines** snap to whole device pixels, so text stays sharp at 1.5×.

Draw lists store text as plain bytes. `text.Renderer` is the bridge: pass
`renderer.textRenderer()` to `draw.replay` and it draws the text commands.

## Damaged fonts

The font reader treats every font as hostile. Every offset is checked, composite glyphs have a
depth and part limit, and kerning lookups have a work budget. A fuzz test feeds it broken fonts
on every test run (`-Dfuzz-rounds` sets how many), and `zig build fuzz-text --fuzz=1M` runs the
coverage-guided fuzzer. A range table out of order, cut short or with a count past the end of the
font loses kerning and nothing else: the binary search reads through the same checked reads, and a
test damages every range table of Inter to prove it.
