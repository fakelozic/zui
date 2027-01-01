#!/usr/bin/env python3
"""Writes the fonts that the tests of joined letters use, and what HarfBuzz's own tool makes of some words.

Nothing in the build runs this; it is kept so the fonts can be made again. It needs fontTools (4.63 or newer) and
`hb-shape` (Fedora's `harfbuzz-devel`):

    python3 joined_fonts.py 'NotoSansArabic[wght].ttf' 'NotoSansHebrew[wght].ttf' 'NotoSansDevanagari[wght].ttf'

NotoArabic-subset.ttf holds the letters of a few words of Noto Sans Arabic, with its weights; NotoHebrew-subset.ttf
and NotoDevanagari-subset.ttf those of Noto Sans Hebrew and Noto Sans Devanagari at one weight. Each has all the forms
and the rules that those letters need. All are under the SIL Open Font License 1.1, whose text is in
OFL-NotoEmoji.txt; whose they are is in THIRD_PARTY.md and in the fonts themselves.
"""

import json
import subprocess
import sys

from fontTools import subset
from fontTools.ttLib import TTFont
from fontTools.varLib import instancer

arabic, hebrew, hindi = sys.argv[1:4]
words = {
    "arabic": ["السلام", "عليكم", "لا", "بِسْمِ", "٢٠٢٧", "،"],
    "hebrew": ["שלום", "עולם", "בְּרֵאשִׁית"],
    "hindi": ["नमस्ते", "हिन्दी", "कि", "क्षत्रिय", "वर्क"],
}


def some(font, text, to):
    options = subset.Options()
    options.name_IDs = [0, 1, 2, 7, 13, 14]
    options.notdef_outline = True
    options.hinting = False
    options.drop_tables += ["vhea", "vmtx", "VVAR", "BASE", "DSIG", "STAT"]
    s = subset.Subsetter(options)
    s.populate(text=text)
    s.subset(font)
    font.save(to)


def weights(path, limits):
    """Keeps only so much of its weights. After the subset, as the tool stumbles over some letters it leaves out."""
    font = TTFont(path)
    instancer.instantiateVariableFont(font, {a.axisTag: limits.get(a.axisTag, a.defaultValue) for a in font["fvar"].axes}, inplace=True)
    font.save(path)


for source, key, to, limits in [
    (arabic, "arabic", "NotoArabic-subset.ttf", {"wght": (400, 700)}),
    (hebrew, "hebrew", "NotoHebrew-subset.ttf", {}),
    (hindi, "hindi", "NotoDevanagari-subset.ttf", {}),
]:
    some(TTFont(source), "".join(words[key]), to)
    weights(to, limits)

with open("joined_fonts.zig", "w") as f:
    f.write("//! What HarfBuzz's `hb-shape` makes of some words in the fonts of joined_fonts.py, which wrote this file.\n\n")
    f.write("/// A glyph, from the left: its number, the byte of the word it starts at, where it goes and how far it moves.\n")
    f.write("pub const Glyph = struct { id: u16, at: u16, x: f32, y: f32, advance: f32 };\n")
    f.write("/// A word and its glyphs.\n")
    f.write("pub const Word = struct { text: []const u8, glyphs: []const Glyph };\n")
    for name, key, path, more in [
        ("arabic", "arabic", "NotoArabic-subset.ttf", []),
        ("arabic_bold", "arabic", "NotoArabic-subset.ttf", ["--variations=wght=700"]),
        ("hebrew", "hebrew", "NotoHebrew-subset.ttf", []),
        ("hindi", "hindi", "NotoDevanagari-subset.ttf", []),
    ]:
        f.write("\n/// %s%s.\npub const %s = [_]Word{\n" % (path, " at weight 700" if more else "", name))
        for word in words[key]:
            # As the word comes to zui's own call: no more said about it than its direction.
            way = "ltr" if key == "hindi" or word == "٢٠٢٧" else "rtl"
            said = subprocess.run(["hb-shape", "--output-format=json", "--no-glyph-names", "--utf8-clusters", "--direction=" + way, "--font-size=upem", *more, path, word], check=True, capture_output=True, text=True).stdout
            glyphs = ", ".join(".{ .id = %d, .at = %d, .x = %d, .y = %d, .advance = %d }" % (g["g"], g["cl"], g["dx"], g["dy"], g["ax"]) for g in json.loads(said))
            f.write('    .{ .text = "%s", .glyphs = &.{ %s } },\n' % (word, glyphs))
        f.write("};\n")
