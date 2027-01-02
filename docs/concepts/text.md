# Text

zui's default text tier reads TrueType and PostScript fonts (`.ttf`, `.otf`, `.ttc`) and draws them itself, in Zig, with no C library.
It is small and fast, and it is enough for most UI labels. This page says how it works and,
plainly, what it can't do.

## What it can't do

- **No emoji until you ask for them**, and then only from a font with colour pictures: see
  [Emoji](#emoji).
- **No letters from other fonts until you ask for them.** A character missing from the font draws as a box.
  One line brings Chinese, Arabic, Hindi and more: see [Letters from other fonts](#letters-from-other-fonts).
- **No ligatures or other OpenType features** in English and other European text, apart from kerning.

## Several looks, and links

`Ui.richText` is a text made of pieces, each with its own weight, size, colour or face, and links among them. It breaks into lines as
one text, so a word may even change its look half way. Its lines lie at the start, in the middle or at the end. This is the
[about example](../../examples/about/main.zig):

<!-- snippet: examples/about/main.zig#view -->
```zig
/// The page.
pub fn view(ui: *zui.Ui, s: *State) void {
    ui.flex(.{ .w = .grow, .h = .grow, .pad = 32, .gap = 16, .align_x = .center, .align_y = .center });
    defer ui.end();
    if (s.page != .about) {
        ui.heading(if (s.page == .news) "What is new" else "Licence");
        if (ui.button("Back", .{})) s.page = .about;
        return;
    }
    const used = ui.richText(&.{
        .{ .words = "Notes\n", .size = 28, .weight = 700 },
        .{ .words = "Version 2.1\n\n", .color = ui.theme.dim },
        .{ .words = "For what you want to keep. It saves " },
        .{ .words = "by itself", .weight = 700 },
        .{ .words = ", on this computer only. Read " },
        .{ .words = "what is new in this version", .link = 1 },
        .{ .words = " or the " },
        .{ .words = "licence", .link = 2 },
        .{ .words = "." },
    }, .{ .@"align" = .center });
    if (used) |link| s.page = if (link == 1) .news else .licence;
}
```

![An app's name, its version, and three lines in the middle with a bold word and two links](../../tests/golden/example-about-dark-1x.png)

- **A piece** says only what is different from the rest. Put the blanks between two pieces into one of them, and `\n` where a new line begins.
- **Lines** are as high as the largest piece in them needs, and all pieces of a line stand on one baseline.
- **A link** has a number, which `richText` gives back once when the link is used: by a click, or with Tab and then Enter or Space. Pieces
  with the same number are one link. In one scope each link needs a number of its own; give two such texts a `scope` each. Tests
  find it by its words: `ui.find(.link, "licence")`. What using it does is the app's business.
- **`.@"align"`** is `.start`, `.center` or `.end`. With the last two the text takes all the width there is. In Hebrew and Arabic the start is at the right.
- **How links look** is in `Theme.link`: their colour, how strong the line under them is at rest and under the pointer, and how much is left of
  the colour while pressed. Where the line lies and how thick it is comes from the font, as its maker put it there.
- **Limits** are a paragraph's: 4096 bytes and 256 lines. Letters of two pieces don't kern with each other, and Arabic ones don't join. The line under a link crosses
  the tails of letters such as "g". Lines aren't stretched to fill the width.

`paragraph`, `note` and `lines` are the same thing with one piece. For drawing of your own, `text.runs.Mixed` breaks such a text into lines
and `text.runs.Parts` says what to draw of each, and where.

## Fonts and faces

`zui.text.Fonts` holds up to 16 faces. Each weight is its own face, from its own file or from a
[variable font](#variable-fonts): there is no synthetic bold. `fonts.byWeight(700)` picks the nearest face by the weight the font
file states.

The fonts are borrowed bytes; zui never copies them. A font can be embedded with `@embedFile`
or mapped from disk: `text.system.first(&text.system.sans)` maps the first of the usual sans
fonts (Inter, Noto Sans, DejaVu Sans) that parses, read-only and private, and gives its path for
the log. A file with several fonts in it (a collection, `.ttc`) works too: `fonts.addFace(bytes, 3)`
takes its fourth. A font file must be a plain file of at most 128 MB. Keep the mapping as long as the
fonts use it; an app that falls back to an embedded face when none is found never fails here.

### The desktop's own fonts

An app that should look like the rest of the desktop takes the fonts the person chose.
`text.desktop.load` adds one face for each role, in order:

<!-- snippet: src/text/docs_test.zig#desktop -->
```zig
/// The desktop's text font at two weights, and its monospace font.
fn desktopFonts(fonts: *text.Fonts, environ: os.Environ) !text.desktop.Loaded {
    return text.desktop.load(fonts, environ, &.{
        .{ .kind = .sans }, // face 0, at the desktop's weight
        .{ .kind = .sans, .weight = 700 }, // face 1
        .{ .kind = .mono }, // face 2
    }, text.desktop.limit_ns);
}
```

- **On KDE** it reads `font=` and `fixed=` from `kdeglobals`: the distribution's, then the
  person's, as KDE does. With neither it takes Plasma's own defaults, Noto Sans and Hack.
  Elsewhere it asks for `sans-serif` and `monospace`.
- **The answers are kept** in `zui/fonts` in the person's cache folder (`$XDG_CACHE_HOME`, or
  `~/.cache`), for all their zui apps, so the next start takes about 0.2 ms. They are asked for
  again when a font was installed or changed, when fontconfig's or the desktop's settings changed,
  and once a day. Deleting the file is always safe. Without a home folder nothing is written.
- `fc-match` finds the files, one run for each role, all at once: about 10 ms in all. **They share
  a time limit** (1 s), so a hung fontconfig can't keep the window from opening; what doesn't
  answer in time gets a common font instead, and `Loaded.unsure` says so.
- A late `fc-match` is left running, as it may be rebuilding fontconfig's cache. Call
  `loaded.late.reap()` now and then to collect it.
- `display` asks for the family's cut for big sizes ("Inter Display"), and `families` names fonts
  of the app's own to try first. `loaded.family(i)` says which one it became.
- Tests and pictures should use an embedded font: these differ on every machine.

### The fonts zui ships

zui ships Inter Medium, Inter Bold and Inter Variable (SIL Open Font License, see
`THIRD_PARTY.md`) as `zui.ui.fonts.inter_medium`, `inter_bold` and `inter_variable`. A program
holds only the ones it names.

## Variable fonts

A variable font is one file with a whole range of designs in it. Inter Variable has every weight
from 100 to 900 (`wght`) and every optical size from 14 to 32 (`opsz`), where letters for big text
are finer and closer than letters for small text. zui draws the font's real outlines, advances and
kerning at any point in that range, not only at the named weights.

`addVariable` makes an **instance**, which is a face like any other:

<!-- snippet: examples/typography/main.zig#instances -->
```zig
var fonts: text.Fonts = .{};
// What the theme's text styles find by weight: see `themed`.
const body = try fonts.addVariable(inter, &.{ .wght(450), .opsz(14) });
const strong = try fonts.addVariable(inter, &.{ .wght(560), .opsz(14) });
_ = try fonts.addVariable(inter, &.{ .wght(640), .opsz(20) });
// What the buttons move.
const sample = try fonts.addVariable(inter, &.{ .wght(start_weight), .opsz(start_optical) });
```

Use its id in a `Style`, or let a theme's `TextStyle` find it by weight. For `zui.run`, pass the
fonts as `.fonts = &state.fonts`; they are borrowed, so keep them as long as the window. The
bytes are shared: an instance is 552 bytes inside `Fonts`, copies nothing and allocates nothing.

To move a face, for a weight that follows a control, call `vary` before the frame's first text:

<!-- snippet: examples/typography/main.zig#vary -->
```zig
/// Draws the specimen for where the axes stand now.
pub fn view(ui: *zui.Ui, s: *State) void {
    // Before any text: this frame is laid out and drawn with the face as it is from here on.
    s.fonts.vary(s.sample, &.{ .wght(s.weight), .opsz(s.optical) }) catch |err| switch (err) {
        error.BadFont, error.NotVariable, error.UnsupportedFont, error.UnknownAxis => unreachable, // `State.init` made it
        error.BadCoordinate => {}, // not a number: the face stays as it was
    };
```

A draw list names its face by id, so a `vary` halfway through a view would draw the text already
in the list with new letters in old places. Nothing else needs doing: the glyph cache and the
damage tracker know instances apart.

`text.axes(bytes)` says what a font offers: each axis's tag, least, default and most.

<!-- snippet: src/text/docs_test.zig#axes -->
```zig
/// Adds a font at its heaviest: a variable one at the end of its weight axis, a static one as is.
fn addHeaviest(fonts: *text.Fonts, bytes: []const u8) !text.FaceId {
    const axes = text.axes(bytes) catch |err| switch (err) {
        error.NotVariable => return fonts.add(bytes),
        else => |e| return e,
    };
    const weight = axes.find("wght") orelse return fonts.addVariable(bytes, &.{});
    return fonts.addVariable(bytes, &.{.wght(weight.max)});
}
```

What happens with other numbers and other fonts:

| You give | You get |
|---|---|
| an axis you don't name | the font's default for it, in `vary` too |
| a value past an axis's end | the end, as in CSS |
| an axis the font doesn't have | `error.UnknownAxis` |
| NaN, an infinity, or one axis twice | `error.BadCoordinate` |
| a static font | `error.NotVariable`: use `add` |
| `avar` version 2, or more than 16 axes | `error.UnsupportedFont` |
| broken variation tables | `error.BadFont`; a broken glyph inside a good font loses only itself |

After an error, `addVariable` has added nothing and `vary` has changed nothing.

Good to know:

- **Optical size is yours to set.** `.opsz` doesn't follow `Style.size` by itself: one face at
  several sizes is one instance. Set it near the size in logical pixels, or make a face for text
  and a face for headings, as the example does.
- **`byWeight` sees instances.** It picks the nearest of *all* faces, the first added on a tie.
  Give the window's text styles the exact weights you added, as `themed` does in the example.
- **Digits** line up with `tabular`, as with any font.
- **Not supported:** alternate glyphs that swap in along an axis (the dollar sign
  with a shorter stroke in heavy weights of some fonts), composite glyphs placed by matching
  points, and a line under the words that gets thicker with the weight: it is the font's default one.
- **Overlapping strokes.** Variable fonts keep strokes as separate, overlapping shapes, and the
  rasteriser adds up what they cover. Letters are therefore counted in sixteenths of a pixel, as
  FreeType does. Counted in whole ones, 78 to 100 of Inter's first 315 characters had a pixel more
  than 10 of 255 too dark at 12 to 22 px, such as the crossbars of `4`, `A` and `t`, the worst by
  128. Now it is 1 to 12, the worst by 22. A letter takes 2 µs longer the first time it is drawn.
- **Kerning** adds up every kerning rule the font has, as HarfBuzz does. Static faces keep zui's
  older reading, which stops at the first rule that names the pair. Inter Medium therefore misses
  some kerning beside quotes, brackets and dashes that Inter Variable has.

[`examples/typography`](../../examples/typography/main.zig) is a small specimen with buttons for
both axes (`./zig-out/bin/typography`):

![The specimen: a big word, a paragraph and a list of departures, all in Inter Variable](../../tests/golden/typography-dark-1x.png)

### What it costs

`zig build bench-typography -Doptimize=safe` measures it with no window. On a Core
i5-12400F, one thread, 2026-12-22 (medians):

| | Static Inter Medium | Inter Variable, between weights |
|---|---|---|
| measure a 63-character line at 15 px | 0.7 µs | 0.7 µs |
| draw a new glyph at 15 px | 1.9 µs | 4.0 µs |
| draw a new glyph at 108 px | 34.6 µs | 38.4 µs |

A glyph is drawn once per instance and size, then comes from the cache at the same price as any
other. Frames of the whole specimen, from building the view to the last pixel in memory:

| | 1000×548 | 1500×822 (1.5×) |
|---|---|---|
| nothing changed | 0.03 ms | 0.03 ms |
| everything again, glyphs known | 0.19 ms | 0.37 ms |
| both axes moving, every glyph of the word and paragraph new | 0.83 ms (p99 1.2) | 1.3 ms (p99 1.9) |

A line that was measured before is cheap: a character's glyph and advance and the kerning between
two glyphs are remembered for every face, in fixed tables of 76 KB that all faces share. Before
that, on 2026-12-12, the frame where nothing changed took 0.38 ms.

None of these frames allocated anything after a short warm-up. The window used 6.0 MB of
resident memory in a private headless KWin, 2.1 MB of it the pixel buffer. These times leave out
the compositor and the display, so they are not a frame rate. A font without an `HVAR` table
lays out slower, because each advance is then worked out from the glyph's outline.

Each instance a moving axis passes through leaves its glyphs in the cache until it is full and
starts again; that is inside the cache's fixed limit (1 MB by default).

## Letters from other fonts

Inter has no Chinese, so a Chinese file name is boxes until the app says where other letters come from. One line
does, where the fonts are loaded:

<!-- snippet: src/text/docs_test.zig#others -->
```zig
/// The app's fonts, with the desktop's for letters they lack.
fn withOthers(bytes: []const u8, environ: os.Environ) !text.Fonts {
    var fonts: text.Fonts = .{};
    _ = try fonts.add(bytes);
    fonts.others = text.desktop.others(environ);
    return fonts;
}
```

From then on everything that takes the fonts uses them: `measure`, `fit`, `wrap`, `ink`, `Pen`, drawing, and `Ui`
with its text fields. The line itself looks for nothing and reads nothing, and an app that only shows text its own
font has never pays for it. [The names example](../../examples/names/main.zig) is a whole app.

![Chinese, Japanese and Korean, a Thai word and accents beside Inter, regular and bold](../../tests/golden/text-others-2x.png)

**Which font.** The one the desktop prefers for that script: fontconfig is asked for `sans-serif` in the language
the script is written in, regular or bold. The answers are the ones GTK and Qt get, except for Chinese beside an English desktop,
where those two may take an old Droid font. Characters shared by Chinese and Japanese are drawn the
way the person's own language draws them (`LC_ALL`, `LC_CTYPE`, `LANG`), otherwise as in China. An app may bring fonts of its own instead: `var
more: text.Others = .init(&.{bytes});` and `fonts.others = &more;`. Both must stay where they are as long as the
fonts do.

- **A whole character comes from one font**, its marks included, so an accent never sits on a letter of another font.
- **It doesn't depend on what was drawn before**: the same words have the same width every time.
- **Fontconfig may take seconds**, when it makes its cache anew: on a new computer, or after fonts were installed. The first letter of a script
  waits 0.3 s for it, and then the window goes on with boxes. `Ui` looks again now and then, waiting for nothing, and draws the letters when they are there.
  An app without `Ui` asks `Others.again` when to draw again.
- **Weight** follows the app's face, in steps of 100, where the other font has weights.
- **Lines break** between Chinese and Japanese characters, which have no spaces, but not before `。` or after `「`.
- **The line box stays the app's own font's.** Ink may rise a quarter of the text's size above and below it, as before,
  and three quarters for the scripts of the next section. What a font draws beyond that is cut.

**What it costs.** Text the app's font has takes the same time as without: drawing it got 1% faster, and laying out
2,171 letters again takes 0.5 µs longer than the 12.6 it took. Measured on a Core i5-12400F, one thread, safe build,
2027-01-01:

| | |
|---|---|
| the first letter of a script, the first time any zui app needs it | 7 to 14 ms: fontconfig is asked |
| the same at every later start | 0.07 to 0.2 ms: the answer is kept in `zui/fonts-regular` and `fonts-bold` in the cache folder |
| drawing a short line of them, once they were drawn before | 5 to 9 µs |
| memory of a window with Chinese, Japanese, Korean and Thai in it | 0.12 MB more of its own; GTK takes 0.95 MB |

## Arabic, Hebrew, Hindi and others

Arabic joins its letters, Hindi puts some before the one they follow, and Arabic and Hebrew run from right to left.
With `fonts.others` set, or a font of the app's own that has the letters, that needs nothing more: `measure`, `fit`, `wrap`,
drawing, `Ui` and its text fields all do it.

**Joining** is done by HarfBuzz, which GTK, Qt and the browsers use too. It is the system's own `libharfbuzz.so.0`, opened
when the first such word is laid out. An app that shows none never opens it, and building needs nothing. On a computer
without it the letters come unjoined, and still in the right direction; `text.shape.why` says what the loader said. Words
of 50 scripts go through it, among them Persian, Urdu, Bengali, Punjabi, Gujarati, Tamil, Telugu, Thai, Khmer, Burmese and
Tibetan.

So does a letter with an accent that no letter of the font has ready, such as "ọ̀" in Yoruba: the accent stands above it.

**From right to left** follows Unicode's rules (UAX #9, Unicode 18.0): an English word or a number inside a Hebrew line still
runs from the left, and brackets turn round. A line runs as its first letter does. That is right for a name or a label. A
line of a longer text needs the direction of that text, or one that starts with "Google" would go the other way:

<!-- snippet: src/text/docs_test.zig#direction -->
```zig
/// Where a line of a longer text goes: at the left edge, or at the right one in Hebrew and Arabic.
fn placeLine(fonts: *const text.Fonts, whole: []const u8, line: []const u8, width: f32) struct { text.Style, f32 } {
    const style: text.Style = .{ .size = 14, .direction = text.direction(whole) };
    const free = width - text.measure(fonts, style, line);
    return .{ style, if (style.direction == .rtl) free else 0 };
}
```

`Ui.paragraph` does this by itself, and starts such lines at the right edge. A label stays where it is put.

- **`Pen` and `Line`.** `Pen` goes through a text in the order it is read, always to the right: for widths. To draw glyphs
  yourself, or to know where a letter is seen, use `text.Line`: `next` gives each glyph where it goes, and `at` says which bytes
  it is of and where their left and right edges are. Several glyphs may be of the same bytes, and `Placed.y` lifts a mark
  above its letter.
- **The caret** is between the letters as they are seen. Where a Hebrew word meets an English one there are two such spots, and
  it stays beside the letter just typed. Selected text that runs both ways is marked in pieces (`text.caret.Marks`). In a line
  that runs from the right, the left key goes on and the right key back.
- **Letter spacing** is left out inside words whose letters touch.
- **Long words** are laid out 48 characters at a time, and still join. Directions are worked out for 512 characters at
  a time: in a longer line that mixes both, a part may stand on the other side of the one before.

**What it costs.** English text does up to 1% more work and takes the same time. Measured on a Core i5-12400F, one
thread, safe build, 2027-01-01, with the fonts already found:

| | |
|---|---|
| the first such word of an app | 0.5 to 0.7 ms and 0.9 MB, nearly all of it HarfBuzz |
| the first word of each further script | 0.1 to 1 ms and 0.1 to 0.3 MB |
| a word that was seen before | 30 to 40 ns a letter; an English letter takes 5 |

What it doesn't do: forms that only one language has where several share a script (Urdu's and Serbian's), and Thai, Khmer
and Burmese lines break only at spaces, as they need a dictionary. A name with a hidden sign that turns it around
("gpj.exe" shown as "exe.jpg") is shown turned around, as Unicode has it: an app that warns of files looks at the bytes.

## Emoji

An emoji is boxes until the app says which font has pictures for them. One line does, where the
fonts are loaded:

<!-- snippet: src/text/docs_test.zig#emoji -->
```zig
/// The app's fonts, with the desktop's emoji.
fn withEmoji(bytes: []const u8, environ: os.Environ) !text.Fonts {
    var fonts: text.Fonts = .{};
    _ = try fonts.add(bytes);
    fonts.emoji = text.desktop.emoji(environ);
    return fonts;
}
```

From then on everything that takes the fonts knows emoji: `measure`, `fit`, `wrap`, `ink`, `Pen`,
drawing, and `Ui` with its text fields. The line itself looks for nothing and reads nothing. The
first emoji does, once in the program's life: `text.desktop.emoji` asks fontconfig for its `emoji`
font and keeps the answer, like the [desktop's own fonts](#the-desktops-own-fonts). An app may bring a
font instead: `var font: text.EmojiFont = .init(bytes);` and `fonts.emoji = &font;`. Both must stay
where they are as long as the fonts do.

![Emoji beside Inter and a monospace font: a pizza, faces, a family, skin tones, flags and keycaps](../../tests/golden/text-emoji-2x.png)

**What is an emoji** is what Unicode says (UTS #51), as in a browser:

| Text | Drawn as |
|---|---|
| 😀, and others that are pictures by themselves | a picture |
| ❤, ☀ and others that are text by themselves | the font's letter; a picture if it has none |
| the same, followed by U+FE0F | a picture |
| anything followed by U+FE0E | the font's letter, if it has one |
| `1`, `#`, `©`, `™` | always letters; `1` with U+20E3 is a keycap, `©` with U+FE0F a picture |
| skin tones, families and professions joined with U+200D, flags | one picture |
| a sequence the font has no picture for | its parts: the people of the family side by side |

Each is one glyph and one [whole character](#whole-characters): no cut or line break falls inside it.

**How big.** As the font has it at the text's size, which in Noto is about 1.25 em wide, but never
higher than the line box of the letters, so a line is as high with emoji as without. Beside a
monospace font an emoji is exactly two cells wide. Emoji fade with the text's alpha; its colour
doesn't touch them, except the few parts a font leaves to it. They sit on whole pixels, so one looks the same wherever it stands.

**What can be drawn:** fonts with `COLR` pictures over TrueType outlines, version 1 (every paint and
blend mode) and version 0 (flat layers), and fonts that keep each picture as a small PNG file (`CBLC`
and `CBDT`). Noto Color Emoji comes in both forms: Fedora installs the first as `Noto-COLRv1.ttf`; Arch,
Debian and Ubuntu the second as `NotoColorEmoji.ttf`. The first is sharp at every size. The pictures of the
second are 136 pixels wide, so emoji larger than that get soft. What can't:

- **Other kinds of pictures** (`sbix`, `SVG`). With only such a font, emoji stay boxes.
- **Variable colour fonts** are drawn at their defaults, and with their first palette.
- **Contextual rules** of the font's `GSUB` table: only its ligatures are used, which hold all of
  Unicode's sequences. A pair of flag letters that is no flag is two letters, where Noto would like a
  flag with a question mark.

**What it costs.** Text with no emoji in it has the same pixels as before and takes the same time, with
the line above or without; only text full of curly quotes and dashes is measured 5% slower with it.
Measured with Noto on a Core i5-12400F, one thread, safe build, 2026-12-23:

| | |
|---|---|
| the line that asks for them, at start-up | 0.3 µs |
| the first emoji: find, map and read the font, then measure | 0.2 to 1 ms; some 12 ms when fontconfig must be asked |
| 200 different emoji at 14 px, first drawn | 12 to 18 ms |
| the same again | 0.12 ms at 1×, 0.20 ms at 2×; laying them out, 0.06 ms |
| their pixels in the cache | 175 KB at 1×, 657 KB at 2× |
| memory for all of it | 4.4 MB at 1×, 5 MB at 2×; 1.5 MB with one emoji |

Pictures are painted once for each size and kept as pixels in the glyph cache, in a block of their
own that grows to what is drawn, up to 8 MB (`GlyphCache.Options.picture_bytes`). When it is full it
starts again. Drawing them again copies them and allocates nothing. The font is mapped, not read
into memory: only the pages of the emoji that were drawn count.

## Measuring and fitting

| Need | Call |
|---|---|
| width of a string | `text.measure(&fonts, style, words)` |
| the part that fits a width, followed by "…" when cut, and its width | `text.fit(&fonts, style, words, max)` |
| lines that fit a width (the last one holds the rest) | `text.wrap(&fonts, style, words, max, lines)` |
| the same breaks with no blank left out, for words that are being written | `text.Breaks` |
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
15 px takes about 14 µs (78 µs before; safe build). Most of that time used to be kerning: the
class and coverage tables are now searched by halves, as HarfBuzz does, since the OpenType spec
keeps their ranges in order.

Cuts fall between whole characters, never inside one: see [Whole characters](#whole-characters).
Bad UTF-8 never fails: each bad byte becomes U+FFFD. A NaN width fits nothing, in `fit` and `wrap`
alike.

`wrap` walks each line once and stops where it is too wide, so its time grows with the text's
length: 2.9 ms for 10,000 characters in 250 lines at 14 px (safe build, Core i5-12400F, median
of 6), where ryos's version, which measured the whole rest for every line, took 784 ms. A word too
long for a line, or a text with no spaces at all, costs no more. Only when a line can get
narrower as it grows (letter spacing below zero that a mark with no width has nothing to set
against, or a font whose kerning pulls a glyph back further than it advances) does it measure the
whole rest of the text for each line, as before.

### Whole characters

What a reader sees as one character can be several code points: a letter and its accents, a
flag, an emoji with a skin tone, a keycap. zui finds them with Unicode's rules for grapheme
clusters (UAX #29, Unicode 18.0), and:

- **never cuts one in two.** `fit` keeps whole characters, and `wrap` breaks a long word between
  them. A space with a mark on it is a character, not a place to break, and so is the space
  after an Arabic number sign; plain spaces around them are trimmed as before.
- **joins a letter and its marks** when the font has the one character for them: "Cafe" with a
  separate U+0301 draws exactly as "Café", the same glyphs, places and width. The marks are those
  from U+0300 to U+036F, the ones Latin, Greek and Cyrillic use, in Unicode's order (NFD). The pen
  looks past a step the font lacks: "e", dot below, circumflex is "ệ" in a font without "ẹ".
- **draws nothing for characters that are never drawn**: joiners, variation selectors, direction
  marks, the soft hyphen and the others Unicode calls default ignorable. They have no width, take
  no letter spacing, and the letters either side kern as if they weren't there, as in HarfBuzz.
  They were the font's "missing" box. The Hangul fillers are the exception, as in HarfBuzz: a font
  that has one draws it.

`Pen` gives one glyph for a European letter joined with its marks, and its `char` spans all their bytes.
Its `code` is then the one character ("é"), which the bytes don't hold.

What it costs: measuring a 49-character ASCII line takes 1% more instructions than before, a line
with accents 1 to 2% more, and wrapping a long plain text 2% fewer (callgrind, safe build).
The tables are 12 KB.

What it doesn't do:

- Lines break only at spaces and between Chinese and Japanese characters. Thai text wraps only where a word is too
  long for a line. A zero-width space is no break either.
- A mark with no ready letter in the font ("x̣", the stress in Russian "а́") is a glyph of its own, which HarfBuzz puts in
  its place. Without HarfBuzz, or when the mark itself is from another font, it is drawn where the pen is.

The tables come from the Unicode Character Database 18.0.0 (see `THIRD_PARTY.md`).
`src/text/testing/unicode.py` writes `src/text/unicode_tables.zig` again, or checks it with
`--check`, and the tests run every line of Unicode's `GraphemeBreakTest.txt`.

`Style` holds the face, size, extra letter spacing and `tabular`.

## Tabular digits

With `tabular = true`, every digit takes the width of the widest digit and sits centred in it.
A clock or a counter then stays still as it ticks. zui does this by spacing, not with the
font's `tnum` feature, so it works with any font.

## Drawing

- **The rasteriser** is a port of font-rs: it finds each pixel's exact coverage from the
  outline's signed area. It also draws icon paths. `Raster.initFine` is for shapes that lie over
  each other.
- **The glyph cache** (`text.GlyphCache`) grows to what is drawn, up to the sizes you choose
  (1 MB of glyphs and 16,384 slots by default), so its defaults cost a few kB for a few lines of
  text. Each glyph is drawn at four positions within a pixel, a quarter apart, so text placed at
  fractional positions keeps even spacing, and at its size rounded to 1/16 px, so close sizes
  share it. Its slot table doubles when three quarters full: 960 glyphs (240 characters at four
  offsets) stay found, 3 µs a pass, where a fixed 1024-slot table missed every one (4.2 ms). Only
  when it is full at its most does it start again, and text bigger than that then misses every
  frame: raise `max_slots` and `bytes` for it. Once a window has drawn its text, later frames
  allocate nothing.
- **Baselines** snap to whole device pixels, so text stays sharp at 1.5×. Text that moves glides
  between them until it stops ([Gliding](drawing.md#gliding)).
- **Letters are fitted to the pixels** (`text.Grid`). On a 1× screen a stroke is 1.3 pixels thick, and one that starts
  between two pixels is grey on both sides. So the level strokes go to whole pixels: first the lines all letters share
  (baseline, "x" height, capitals), then the bars of "e" and "A". The heights are those FreeType's light hinting gives,
  which browsers and Electron apps show on Linux: 14 px Inter has an "x" of 8 pixels, not 7.7, and an "H" of 11. An
  upright stroke moves by a quarter of a pixel at most. Widths and spacing stay the font's, so `measure` says the same
  with and without. Up to 40 device pixels an em letters are fitted in full, from 72 not at all, and in between less and
  less, so growing text never jumps. `Grid.off` draws the font as it is; with `zui.run`, set `Options.grid`, and with a
  cache of your own `GlyphCache.Options.grid`.
- **Contrast**: letters are mixed with what is under them a little by light, so that light words on dark aren't
  too thin ([Contrast](drawing.md#contrast)).

Draw lists store text as plain bytes. `text.Renderer` is the bridge: pass
`renderer.textRenderer()` to `draw.replay` and it draws the text commands.

## Damaged fonts

The font reader treats every font as hostile. Every offset is checked, composite glyphs have a
depth and part limit, and kerning lookups have a work budget. A fuzz test feeds it broken fonts
on every test run (`-Dfuzz-rounds` sets how many), and `zig build fuzz-text --fuzz=1M` runs the
coverage-guided fuzzer. Both also damage the tables of a variable font, and those of two emoji fonts: painting a picture
has a limit on how deep its paints nest, how many layers it keeps and how much work it is, and one that
goes past it isn't drawn. A range table out of order, cut short or with a count past the end of the
font loses kerning and nothing else: the binary search reads through the same checked reads, and a
test damages every range table of Inter to prove it.
