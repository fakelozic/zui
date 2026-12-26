#!/usr/bin/env python3
"""Writes the three colour fonts the emoji tests draw from.

Nothing in the build runs this; it is kept so the fonts can be made again. It needs fontTools (4.69):

    python3 emoji_fonts.py Noto-COLRv1.ttf NotoEmoji-subset.ttf ColorPaints.ttf NotoColorEmoji.ttf NotoStrikes-subset.ttf

NotoEmoji-subset.ttf holds some 60 of Noto Color Emoji's pictures (version 2.057), under the same
licence: OFL-NotoEmoji.txt beside it.

NotoStrikes-subset.ttf holds a few of them as small PNG files, from the form of the same font that Arch,
Debian and Ubuntu install.

ColorPaints.ttf is zui's own: squares and triangles painted with every kind of paint, every blend mode
and the flat layers of version 0, one on each character from U+1F600. Noto uses less than half of them.
"""

import sys

from fontTools import subset
from fontTools.colorLib import builder
from fontTools.fontBuilder import FontBuilder
from fontTools.pens.ttGlyphPen import TTGlyphPen
from fontTools.ttLib import TTFont

noto, small, paints, strikes, few = sys.argv[1:6]

# ── Some of Noto ─────────────────────────────────────────────────────────────────────────────

words = "😀😂🥹❤☀⚠✌👍🏽🏿🔥🎉🍕🌈🏳🌊👓☠👩👨👧🔬🚀♂🏃🇫🇷🇩🇪1#⃣🏴\u200d" + "".join(chr(0xE0000 + ord(c)) for c in "gbsct") + "\U000e007f"


def some(of, text, to, name):
    options = subset.Options()
    options.layout_features = ["*"]
    options.name_IDs = [0, 1, 2, 7, 13, 14]
    options.notdef_outline = True
    options.drop_tables += ["vhea", "vmtx"]
    font = subset.load_font(of, options)
    s = subset.Subsetter(options)
    s.populate(text=text)
    s.subset(font)
    for record in font["name"].names:
        if record.nameID == 1:
            record.string = name
    # A date from the clock would change the file each time.
    font["head"].modified = font["head"].created
    subset.save_font(font, to, options)


some(noto, words, small, "zui test emoji (from Noto Color Emoji)")
some(strikes, "😀❤👍🏽🔥🍕👩👧\u200d🇫🇷1#⃣", few, "zui test strikes (from Noto Color Emoji)")

# ── Every paint there is ─────────────────────────────────────────────────────────────────────

EM = 1000


def outline(*contours):
    pen = TTGlyphPen(None)
    for points in contours:
        pen.moveTo(points[0])
        for p in points[1:]:
            pen.lineTo(p)
        pen.closePath()
    return pen.glyph()


def disc(cx, cy, r):
    pen = TTGlyphPen(None)
    k = r * 0.4142
    pen.moveTo((cx + r, cy))
    for (ax, ay), (bx, by), (x, y) in (
        ((1, -k / r), (k / r, -1), (0, -1)),
        ((-k / r, -1), (-1, -k / r), (-1, 0)),
        ((-1, k / r), (-k / r, 1), (0, 1)),
        ((k / r, 1), (1, k / r), (1, 0)),
    ):
        pen.qCurveTo((round(cx + ax * r), round(cy + ay * r)), (round(cx + bx * r), round(cy + by * r)), (cx + x * r, cy + y * r))
    pen.closePath()
    return pen.glyph()


glyphs = {
    ".notdef": outline([(100, 0), (100, 700), (600, 700), (600, 0)]),
    "square": outline([(100, -100), (100, 700), (900, 700), (900, -100)]),
    "small": outline([(300, 100), (300, 500), (700, 500), (700, 100)]),
    "arrow": outline([(100, -100), (500, 700), (900, 200)]),
    "disc": disc(500, 300, 400),
    "left": disc(360, 300, 260),
    "right": disc(640, 300, 260),
}
palette = [(0.9, 0.2, 0.1, 1), (0.1, 0.5, 0.9, 1), (1, 0.8, 0.1, 1), (0.1, 0.6, 0.3, 1), (0.5, 0.1, 0.6, 0.5), (1, 1, 1, 1), (0, 0, 0, 1)]


def solid(i, alpha=1.0):
    return {"Format": 2, "PaletteIndex": i, "Alpha": alpha}


def line(*stops, extend="pad"):
    return {"Extend": extend, "ColorStop": [{"StopOffset": at, "PaletteIndex": i, "Alpha": a} for at, i, a in stops]}


def glyph(name, paint):
    return {"Format": 10, "Glyph": name, "Paint": paint}


def layers(*l):
    return {"Format": 1, "Layers": list(l)}


three = ((0.1, 0, 1.0), (0.5, 2, 1.0), (0.9, 1, 1.0))
faded = ((0.0, 0, 1.0), (1.0, 1, 0.0))


def linear(*p, stops=three, extend="pad"):
    return dict(zip(("x0", "y0", "x1", "y1", "x2", "y2"), p), Format=4, ColorLine=line(*stops, extend=extend))


def radial(*p, stops=three, extend="pad"):
    return dict(zip(("x0", "y0", "r0", "x1", "y1", "r1"), p), Format=6, ColorLine=line(*stops, extend=extend))


def sweep(start, end, stops=three, extend="pad"):
    return {"Format": 8, "ColorLine": line(*stops, extend=extend), "centerX": 500, "centerY": 300, "startAngle": start, "endAngle": end}


def modes(mode):
    # Both shapes half see-through somewhere, so every part of the formula counts.
    under = glyph("left", linear(100, 0, 620, 0, 100, 700, stops=((0, 0, 1.0), (1, 2, 0.6))))
    over = glyph("right", linear(0, 40, 0, 560, 700, 40, stops=((0, 1, 1.0), (1, 3, 0.5))))
    return {"Format": 32, "SourcePaint": over, "CompositeMode": mode, "BackdropPaint": under}


arrow = glyph("arrow", solid(1))
back = glyph("square", solid(2, 0.4))
pictures = [
    glyph("disc", solid(0)),
    glyph("square", solid(1, 0.5)),
    glyph("square", linear(100, 0, 900, 0, 100, 700)),
    glyph("square", linear(300, 0, 500, 200, 500, 0, extend="repeat")),
    glyph("square", linear(300, 0, 500, 200, 100, 300, extend="reflect")),
    glyph("square", linear(100, 300, 900, 300, 100, 700, stops=faded)),
    glyph("square", linear(100, 300, 900, 300, 100, 700, stops=((0.4, 0, 1.0), (0.4, 1, 1.0)))),
    glyph("square", radial(500, 300, 0, 500, 300, 400)),
    glyph("square", radial(400, 300, 50, 560, 320, 300)),
    glyph("square", radial(300, 300, 60, 700, 300, 160)),
    glyph("square", radial(300, 300, 120, 700, 340, 120)),
    glyph("square", radial(400, 300, 40, 480, 300, 200, extend="repeat")),
    glyph("square", radial(400, 300, 200, 480, 300, 40, extend="reflect")),
    glyph("square", sweep(0, 360)),
    glyph("square", sweep(45, 200, stops=faded)),
    glyph("square", sweep(300, 60, extend="reflect")),
    glyph("square", sweep(30, 120, extend="repeat")),
    layers(back, {"Format": 12, "Paint": arrow, "Transform": (0.6, 0.2, -0.3, 0.7, 250, 40)}),
    layers(back, {"Format": 14, "Paint": arrow, "dx": 80, "dy": -60}),
    layers(back, {"Format": 16, "Paint": arrow, "scaleX": 0.5, "scaleY": 1.2}),
    layers(back, {"Format": 18, "Paint": arrow, "scaleX": 0.5, "scaleY": 0.8, "centerX": 900, "centerY": 200}),
    layers(back, {"Format": 20, "Paint": arrow, "scale": 0.6}),
    layers(back, {"Format": 22, "Paint": arrow, "scale": 0.6, "centerX": 900, "centerY": 700}),
    layers(back, {"Format": 24, "Paint": arrow, "angle": 15}),
    layers(back, {"Format": 26, "Paint": arrow, "angle": -100, "centerX": 500, "centerY": 300}),
    layers(back, {"Format": 28, "Paint": arrow, "xSkewAngle": 20, "ySkewAngle": 0}),
    layers(back, {"Format": 30, "Paint": arrow, "xSkewAngle": -15, "ySkewAngle": 25, "centerX": 500, "centerY": 300}),
    # A gradient that is turned while its shape isn't, and one shape cut out of another.
    glyph("disc", {"Format": 26, "Paint": linear(100, 0, 900, 0, 100, 700), "angle": 60, "centerX": 500, "centerY": 300}),
    glyph("disc", layers(glyph("square", solid(3)), arrow)),
    glyph("arrow", glyph("disc", radial(500, 300, 0, 500, 300, 400))),
    # Another picture, moved; and the text's own colour.
    layers({"Format": 14, "Paint": {"Format": 11, "Glyph": "p0"}, "dx": 100, "dy": 100}, glyph("small", solid(1))),
    layers(glyph("disc", solid(0xFFFF, 0.5)), glyph("small", solid(0xFFFF))),
    # Cut to a shape after they are put together.
    glyph("arrow", modes("screen")),
]
names = "clear src dest src_over dest_over src_in dest_in src_out dest_out src_atop dest_atop xor plus screen overlay darken lighten color_dodge color_burn hard_light soft_light difference exclusion multiply hsl_hue hsl_saturation hsl_color hsl_luminosity"
pictures += [modes(m) for m in names.split()]
# Version 0: flat layers.
pictures += [[("square", 2), ("disc", 0), ("small", 1)], [("arrow", 0xFFFF)]]

order = list(glyphs) + [f"p{i}" for i in range(len(pictures))]
table = dict(glyphs)
for i in range(len(pictures)):
    table[f"p{i}"] = outline([(0, -200), (0, 800), (1000, 800), (1000, -200)])
fb = FontBuilder(EM, isTTF=True)
fb.setupGlyphOrder(order)
fb.setupCharacterMap({0x1F600 + i: f"p{i}" for i in range(len(pictures))})
fb.setupGlyf(table)
fb.setupHorizontalMetrics({g: (EM, table[g].xMin if table[g].numberOfContours else 0) for g in order})
fb.setupHorizontalHeader(ascent=800, descent=-200)
fb.setupNameTable({"familyName": "zui test paints", "styleName": "Regular"})
fb.setupOS2(sTypoAscender=800, sTypoDescender=-200, usWinAscent=800, usWinDescent=200)
fb.setupPost(keepGlyphNames=False)
fb.updateHead(created=0, modified=0)
font = fb.font
clips = {f"p{i}": (0, -200, 1000, 800) for i, p in enumerate(pictures) if isinstance(p, dict)}
font["COLR"] = builder.buildCOLR({f"p{i}": p for i, p in enumerate(pictures)}, glyphMap=font.getReverseGlyphMap(), clipBoxes=clips, allowLayerReuse=True)
font["CPAL"] = builder.buildCPAL([palette])
font.recalcTimestamp = False
font.save(paints)
