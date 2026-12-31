#!/usr/bin/env python3
"""Writes the fonts that the tests of PostScript outlines and of letters from other fonts use.

Nothing in the build runs this; it is kept so the fonts can be made again. It needs fontTools (4.63 or newer):

    python3 other_fonts.py NotoSansCJK-VF.ttc 'NotoSansThai[wght].ttf'

NotoHan-subset.otf holds some 40 characters of Noto Sans CJK (2.004) with its weights (`CFF2`), and
NotoHanStatic-subset.otf a few of them at one weight (`CFF `). NotoThai-subset.ttf holds some letters and marks of
Noto Sans Thai. All three are under the SIL Open Font License 1.1, whose text is in
OFL-NotoEmoji.txt; whose they are is in THIRD_PARTY.md and in the fonts themselves.

CffSteps.otf is zui's own: one glyph for each kind of step a `CFF ` glyph can take.

It also writes other_fonts.zig: what fontTools says each glyph is.
"""

import sys

from fontTools import subset
from fontTools.fontBuilder import FontBuilder
from fontTools.misc.psCharStrings import T2CharString
from fontTools.pens.areaPen import AreaPen
from fontTools.pens.boundsPen import ControlBoundsPen
from fontTools.ttLib import TTFont
from fontTools.varLib import instancer

cjk, thai = sys.argv[1:3]
han = "漢字文件夹报告写真ひらがなカタっー、。「」한국어각나x"


def some(font, text, to):
    options = subset.Options()
    options.name_IDs = [0, 1, 2, 7, 13, 14]
    options.notdef_outline = True
    options.layout_features = []
    options.drop_tables += ["vhea", "vmtx", "VORG", "VVAR", "BASE", "DSIG", "GDEF", "GPOS", "GSUB", "STAT"]
    s = subset.Subsetter(options)
    s.populate(text=text)
    s.subset(font)
    font.save(to)


some(TTFont(cjk, fontNumber=2), han, "NotoHan-subset.otf")
some(TTFont(thai), "สวัดีน้ำ", "NotoThai-subset.ttf")
static = instancer.instantiateVariableFont(TTFont("NotoHan-subset.otf"), {"wght": 400}, downgradeCFF2=True)
some(static, "漢ひ한x", "NotoHanStatic-subset.otf")

steps = {
    "a": "10 100 100 rmoveto 200 hlineto 200 vlineto -200 hlineto endchar",
    # A width before the first step, hints and a mask of two bytes.
    "b": "50 10 20 30 40 50 60 70 80 10 20 30 40 hstemhm 5 5 5 5 5 5 hintmask 0 0 100 hmoveto 300 400 rlineto -300 100 rlineto endchar",
    "c": "100 vmoveto 50 100 100 50 60 -200 rrcurveto endchar",
    "d": "100 100 rmoveto 100 50 60 70 80 90 rrcurveto 20 -300 rcurveline endchar",
    "e": "100 100 rmoveto 200 10 20 200 -50 60 -70 -80 -90 10 rlinecurve endchar",
    "f": "100 100 rmoveto 5 100 20 60 100 100 20 60 100 vvcurveto endchar",
    "g": "100 100 rmoveto 5 100 20 60 100 100 20 60 100 hhcurveto endchar",
    "h": "100 100 rmoveto 100 20 60 100 100 20 60 100 7 vhcurveto endchar",
    "i": "100 100 rmoveto 100 20 60 100 100 20 60 100 100 20 60 100 7 hvcurveto endchar",
    "j": "100 100 rmoveto 50 60 10 70 50 60 -80 hflex 0 -200 rlineto endchar",
    "k": "100 100 rmoveto 50 5 60 10 70 5 50 -5 60 -10 70 -5 50 flex 0 -200 rlineto endchar",
    "l": "100 100 rmoveto 50 5 60 10 70 50 60 -10 70 hflex1 0 -200 rlineto endchar",
    "m": "100 100 rmoveto 50 5 60 10 70 5 50 -5 60 -10 70 flex1 0 -200 rlineto endchar",
    "n": "100 100 rmoveto 5 100 50 60 70 80 90 10 20 30 40 -300 rrcurveto endchar",
    # Subroutines: one of the font's, which calls one of all fonts'.
    "o": "100 100 rmoveto -107 callsubr endchar",
    "p": "100.5 100.25 rmoveto 200 100 -200 -300 hlineto 1000 -1000 rlineto endchar",
}


def program(text):
    out = []
    words = text.split()
    i = 0
    while i < len(words):
        w = words[i]
        if w == "hintmask":
            out += [w, bytes([int(words[i + 1]), int(words[i + 2])])]
            i += 3
            continue
        try:
            out.append(int(w))
        except ValueError:
            try:
                out.append(float(w))
            except ValueError:
                out.append(w)
        i += 1
    return out


order = [".notdef"] + list(steps)
fb = FontBuilder(1000, isTTF=False)
fb.setupGlyphOrder(order)
fb.setupCharacterMap({ord(c): c for c in steps})
empty = T2CharString(program=["endchar"])
fb.setupCFF("CffSteps", {"FullName": "CffSteps"}, {".notdef": empty, **{c: T2CharString(program=program(p)) for c, p in steps.items()}}, {})
top = fb.font["CFF "].cff.topDictIndex[0]
top.Private.Subrs = __import__("fontTools.cffLib", fromlist=["SubrsIndex"]).SubrsIndex()
top.Private.Subrs.append(T2CharString(program=program("300 0 rlineto -107 callgsubr return")))
fb.font["CFF "].cff.GlobalSubrs.append(T2CharString(program=program("-100 200 rlineto return")))
for g in top.CharStrings.values():
    g.private = top.Private
    g.globalSubrs = fb.font["CFF "].cff.GlobalSubrs
fb.setupHorizontalMetrics({g: (600, 0) for g in order})
fb.setupHorizontalHeader(ascent=900, descent=-200)
fb.setupNameTable({"familyName": "CffSteps", "styleName": "Regular"})
fb.setupOS2()
fb.setupPost()
fb.save("CffSteps.otf")


def facts(path, at=None):
    font = TTFont(path)
    glyphs = font.getGlyphSet(location={"wght": at} if at else None)
    rows = []
    for code, name in sorted(font.getBestCmap().items()):
        area, box = AreaPen(glyphs), ControlBoundsPen(glyphs)
        glyphs[name].draw(area)
        glyphs[name].draw(box)
        b = box.bounds or (0, 0, 0, 0)
        rows.append("    .{ .code = 0x%x, .advance = %.2f, .area = %.0f, .box = .{ %s } }," % (code, glyphs[name].width, area.value, ", ".join("%.2f" % v for v in b)))
    return rows


with open("other_fonts.zig", "w") as f:
    f.write("//! What fontTools says the glyphs of the fonts of other_fonts.py are, which wrote this file.\n\n")
    f.write("/// A glyph: how far it moves the pen, the area inside its outline and the box round all its points.\n")
    f.write("pub const Glyph = struct { code: u21, advance: f32, area: f32, box: [4]f32 };\n")
    for name, path, at in [("steps", "CffSteps.otf", None), ("static", "NotoHanStatic-subset.otf", None), ("thin", "NotoHan-subset.otf", 100), ("regular", "NotoHan-subset.otf", 400), ("bold", "NotoHan-subset.otf", 700)]:
        f.write("\n/// %s%s.\npub const %s = [_]Glyph{\n%s\n};\n" % (path, " at weight %d" % at if at else "", name, "\n".join(facts(path, at))))
