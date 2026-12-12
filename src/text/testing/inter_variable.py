#!/usr/bin/env python3
"""Writes inter_variable.zig: what fontTools and HarfBuzz make of instances of Inter Variable.

The values zui's variable fonts are tested against come from here, not from zui. Nothing in the
build runs this; it is kept so the numbers can be checked or made again:

    python3 src/text/testing/inter_variable.py > src/text/testing/inter_variable.zig
    zig fmt src/text/testing/inter_variable.zig

Needs fontTools and hb-shape. Run it from the repo's root.
"""

import subprocess
import fontTools
from fontTools.misc.fixedTools import floatToFixedToFloat
from fontTools.pens.basePen import decomposeQuadraticSegment
from fontTools.pens.recordingPen import DecomposingRecordingPen
from fontTools.ttLib import TTFont
from fontTools.varLib.models import normalizeLocation
from fontTools.varLib.varStore import VarStoreInstancer

PATH = "assets/fonts/InterVariable.ttf"
INSTANCES = [(400, 14), (100, 14), (900, 32), (437, 19.5), (583.7, 14), (650, 24), (250, 28.3)]
# A space, simple glyphs, digits, and composites: one accent, an accent over a round letter's own
# mark, two accents, and one part used twice.
CHARS = " Ag&Q0179.,…{éÅếj½ŵ"
OUTLINES = ["g", "ế"]
PAIRS = ["AV", "To", "Wa", "Ty", "r,", "P.", "Yo", "T…", "11", "L'", '"A', "7.", "-T", "(A", "xx"]
LINES = ["AVATAR Wave, Type.", "12:07 “To Yonkers” (Tÿ) 7.1", "Été à Łódź…"]
FEATURES = "-ccmp,-calt,-liga,-clig,-locl,-rlig,-rclt,-mark,-mkmk,kern"

font = TTFont(PATH, lazy=False)
cmap = font.getBestCmap()
axes = {a.axisTag: (a.minValue, a.defaultValue, a.maxValue) for a in font["fvar"].axes}


def to_2_14(location):
    return {tag: floatToFixedToFloat(v, 14) for tag, v in location.items()}


def normalized(wght, opsz):
    """The instance's place on the font's own scale, rounded as the file stores coordinates."""
    plain = to_2_14(normalizeLocation({"wght": wght, "opsz": opsz}, axes))
    return to_2_14(font["avar"].renormalizeLocation(plain, font))


def quads(glyphs, name):
    """The outline as (from, control, to) quadratics; control is None for a straight line."""
    pen = DecomposingRecordingPen(glyphs)
    glyphs[name].draw(pen)
    at = start = None
    for op, args in pen.value:
        if op == "moveTo":
            at = start = args[0]
        elif op == "lineTo":
            yield at, None, args[0]
            at = args[0]
        elif op == "qCurveTo":
            assert args[-1] is not None
            for control, to in decomposeQuadraticSegment(args):
                yield at, control, to
                at = to
        elif op == "closePath" and at != start:
            yield at, None, start


def shape(glyphs, name):
    """Signed area, centroid and control-point box."""
    area = mx = my = 0.0
    xs, ys = [], []
    for a, c, b in quads(glyphs, name):
        steps = [a, b]
        if c is not None:
            steps = [((1 - t) ** 2 * a[0] + 2 * (1 - t) * t * c[0] + t * t * b[0],
                      (1 - t) ** 2 * a[1] + 2 * (1 - t) * t * c[1] + t * t * b[1]) for t in (i / 16 for i in range(17))]
        for p, q in zip(steps, steps[1:]):
            cross = p[0] * q[1] - q[0] * p[1]
            area += cross / 2
            mx += cross * (p[0] + q[0]) / 6
            my += cross * (p[1] + q[1]) / 6
        for p in (a, c, b):
            if p is not None:
                xs.append(p[0])
                ys.append(p[1])
    if not xs:
        return [0] * 7
    return [area, mx / area, my / area, min(xs), min(ys), max(xs), max(ys)]


def kern(location, left, right):
    """The sum, over the kern feature's lookups, of each one's first subtable with the pair."""
    gpos = font["GPOS"].table
    store = VarStoreInstancer(font["GDEF"].table.VarStore, font["fvar"].axes, location)
    lookups = {i for r in gpos.FeatureList.FeatureRecord if r.FeatureTag == "kern" for i in r.Feature.LookupListIndex}
    total = 0.0
    for i in sorted(lookups):
        for sub in gpos.LookupList.Lookup[i].SubTable:
            sub = getattr(sub, "ExtSubTable", sub)
            if left not in sub.Coverage.glyphs:
                continue
            if sub.Format == 1:
                records = sub.PairSet[sub.Coverage.glyphs.index(left)].PairValueRecord
                value = next((r.Value1 for r in records if r.SecondGlyph == right), None)
                if value is None:
                    continue
            else:
                first = sub.Class1Record[sub.ClassDef1.classDefs.get(left, 0)]
                value = first.Class2Record[sub.ClassDef2.classDefs.get(right, 0)].Value1
            total += getattr(value, "XAdvance", 0)
            device = getattr(value, "XAdvDevice", None)
            if device is not None:
                assert device.DeltaFormat == 0x8000
                total += store[(device.StartSize << 16) + device.EndSize]
            break
    return total


def zig(text):
    return '"' + text.replace("\\", "\\\\").replace('"', '\\"') + '"'


def number(v):
    return f"{v:.3f}".rstrip("0").rstrip(".") if v else "0"


hb = subprocess.run(["hb-shape", "--version"], capture_output=True, text=True, check=True).stdout.split("\n")[0].split()[-1]
print(f"""//! Instances of Inter Variable 4.001 as fontTools {fontTools.version} and HarfBuzz {hb} see them: the values zui's
//! variable fonts are tested against. Written by inter_variable.py; don't edit it by hand.
//! Everything is in font units (2048 an em). fontTools' values aren't rounded; HarfBuzz rounds
//! each glyph's advance and kerning to whole units.

/// One instance: its settings, and its place on the axes after `avar`, as 2.14 fixed point in the
/// font's own order (`opsz`, then `wght`).
pub const Instance = struct {{ wght: f32, opsz: f32, coords: [2]i16 }};
/// A character's glyph in an instance: its advance, its outline's signed area and centroid, and
/// the box around all its points.
pub const Glyph = struct {{ in: usize, char: []const u8, advance: f32, area: f64, centre: [2]f64, box: [4]f32 }};
/// Every point of an outline (on the curve, and controls), in no order that matters.
pub const Outline = struct {{ in: usize, char: []const u8, points: []const [2]f32 }};
/// The kerning between two characters.
pub const Pair = struct {{ in: usize, chars: []const u8, kern: f32 }};
/// A line's width as HarfBuzz lays it out, with kerning and no other feature.
pub const Line = struct {{ in: usize, words: []const u8, width: f32 }};
""")
glyph_sets = []
print("/// The instances.\npub const instances = [_]Instance{")
for wght, opsz in INSTANCES:
    at = normalized(wght, opsz)
    glyph_sets.append((at, font.getGlyphSet(location=at, normalized=True)))
    print(f"    .{{ .wght = {wght}, .opsz = {opsz}, .coords = .{{ {round(at['opsz'] * 16384)}, {round(at['wght'] * 16384)} }} }},")
print("};\n\n/// The glyphs.\npub const glyphs = [_]Glyph{")
for i, (_, glyphs) in enumerate(glyph_sets):
    for char in CHARS:
        name = cmap[ord(char)]
        area, cx, cy, *box = shape(glyphs, name)
        print(f"    .{{ .in = {i}, .char = {zig(char)}, .advance = {number(glyphs[name].width)}, .area = {number(area)}, "
              f".centre = .{{ {number(cx)}, {number(cy)} }}, .box = .{{ {', '.join(map(number, box))} }} }},")
print("};\n\n/// Whole outlines at two in-between instances.\npub const outlines = [_]Outline{")
for i in (3, 5):
    for char in OUTLINES:
        points = {(number(p[0]), number(p[1])) for q in quads(glyph_sets[i][1], cmap[ord(char)]) for p in q if p}
        rows = ", ".join(f".{{ {x}, {y} }}" for x, y in sorted(points, key=lambda p: (float(p[0]), float(p[1]))))
        print(f"    .{{ .in = {i}, .char = {zig(char)}, .points = &.{{ {rows} }} }},")
print("};\n\n/// The pairs.\npub const pairs = [_]Pair{")
for i, (at, _) in enumerate(glyph_sets):
    for pair in PAIRS:
        print(f"    .{{ .in = {i}, .chars = {zig(pair)}, .kern = {number(kern(at, cmap[ord(pair[0])], cmap[ord(pair[1])]))} }},")
print("};\n\n/// The lines.\npub const lines = [_]Line{")
for i, (wght, opsz) in enumerate(INSTANCES):
    for words in LINES:
        out = subprocess.run(["hb-shape", PATH, words, f"--variations=wght={wght},opsz={opsz}", f"--features={FEATURES}",
                              "--no-clusters", "--no-glyph-names", "--direction=ltr"], capture_output=True, text=True, check=True).stdout
        width = sum(int(g.split("+")[1]) for g in out.strip().strip("[]").split("|"))
        print(f"    .{{ .in = {i}, .words = {zig(words)}, .width = {width} }},")
print("};")
