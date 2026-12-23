#!/usr/bin/env python3
"""Writes ../unicode_tables.zig from the Unicode Character Database, and checks it against it.

Nothing in the build runs this; it is kept so the tables can be checked or made again:

    python3 -I src/text/testing/unicode.py > src/text/unicode_tables.zig
    python3 -I src/text/testing/unicode.py --check

Needs the database's files, version 18.0.0: Fedora's `unicode-ucd` package, or a folder with the
same files named as the last argument. GraphemeBreakTest.txt next to this script is
`auxiliary/GraphemeBreakTest.txt` of the same version, unchanged; `--check` compares it too.
The output is already as `zig fmt` leaves it. A new version of Unicode: change VERSION, copy the
test file, write the tables, and read the rules in UAX #29 again (18.0 changed GB9c).
"""

import io
import os
import sys

VERSION = "18.0.0"
HERE = os.path.dirname(os.path.abspath(__file__))
args = sys.argv[1:]
check = "--check" in args
folders = [a for a in args if a != "--check"]
UCD = folders[0] if folders else "/usr/share/unicode/ucd"


def lines(path):
    """The data lines of one file of the database, split into fields; its version is checked."""
    with open(os.path.join(UCD, path), encoding="utf-8") as f:
        text = f.read().splitlines()
    # UnicodeData.txt has no header; the files read beside it have.
    if path != "UnicodeData.txt" and not any(VERSION in l or "Version: 18.0" in l for l in text[:12]):
        raise SystemExit(f"{path} isn't from Unicode {VERSION}")
    for line in text:
        line = line.split("#")[0].strip()
        if line and not line.startswith("@"):
            yield [field.strip() for field in line.split(";")]


def span(field):
    first, _, last = field.partition("..")
    return range(int(first, 16), int(last or first, 16) + 1)


# ── Classes: Grapheme_Cluster_Break, Extended_Pictographic and Indic_Conjunct_Break in one ──────

GCB = {
    "CR": "cr", "LF": "lf", "Control": "control", "Extend": "extend", "ZWJ": "zwj",
    "Regional_Indicator": "regional", "Prepend": "prepend", "SpacingMark": "spacing",
    "L": "l", "V": "v", "T": "t",
    # Worked out from the code point: see `unicode.class`.
    "LV": None, "LVT": None,
}
classes = {}
for f in lines("auxiliary/GraphemeBreakProperty.txt"):
    if f[1] not in GCB:
        raise SystemExit("a new Grapheme_Cluster_Break value: " + f[1])
    for c in span(f[0]):
        if GCB[f[1]]:
            classes[c] = GCB[f[1]]
        else:
            assert 0xAC00 <= c <= 0xD7A3 and ((c - 0xAC00) % 28 == 0) == (f[1] == "LV"), hex(c)
for f in lines("emoji/emoji-data.txt"):
    if f[1] == "Extended_Pictographic":
        for c in span(f[0]):
            assert c not in classes, hex(c)
            classes[c] = "pictograph"
for f in lines("DerivedCoreProperties.txt"):
    if f[1] != "InCB":
        continue
    for c in span(f[0]):
        if f[2] == "Consonant":
            assert c not in classes, hex(c)
            classes[c] = "consonant"
        elif f[2] == "Linker":
            # Three linkers are letters in 18.0: they join what follows, not what is before.
            assert classes.get(c) in ("extend", None), hex(c)
            classes[c] = "linker" if c in classes else "letter_linker"
        elif f[2] == "Extend":
            # U+200D is one too: its class says so by itself.
            assert classes.get(c) in ("extend", "zwj"), hex(c)
            if classes[c] == "extend":
                classes[c] = "conjunct_extend"
        else:
            raise SystemExit("a new Indic_Conjunct_Break value: " + f[2])
runs, last = [], "other"
for c in range(0x110000):
    now = classes.get(c, "other")
    if now != last:
        runs.append((c, now))
        last = now

# ── Emoji: how each is shown when nothing after it says ──────────────────────────────────────

emoji = {}
for f in lines("emoji/emoji-data.txt"):
    if f[1] in ("Emoji", "Emoji_Presentation", "Emoji_Modifier_Base"):
        for c in span(f[0]):
            emoji.setdefault(c, set()).add(f[1])
# The digits, "#" and "*" are only ever keycaps, which `emoji.zig` knows by themselves.
emoji = {c: kinds for c, kinds in emoji.items() if c >= 0x80}
assert all("Emoji" in kinds for kinds in emoji.values())
assert min(c for c in emoji if c > 0xAE) == 0x203C, "unicode.maybeEmoji"
emoji_runs, last = [], (False, "none")
for c in range(0x110000):
    kinds = emoji.get(c, ())
    now = ("Emoji_Modifier_Base" in kinds, "picture" if "Emoji_Presentation" in kinds else "text" if kinds else "none")
    if now != last:
        emoji_runs.append((c, *now))
        last = now

# ── Characters that are never drawn ──────────────────────────────────────────────────────────

# HarfBuzz leaves these four to the font (hb-unicode.hh): fonts give the Hangul fillers a width,
# and people type U+3164 for its blank. `unicode.filler` names them.
FILLERS = {0x115F, 0x1160, 0x3164, 0xFFA0}
hidden = []
ignorable = set()
for f in lines("DerivedCoreProperties.txt"):
    if f[1] == "Default_Ignorable_Code_Point":
        ignorable.update(span(f[0]))
assert FILLERS <= ignorable
for c in sorted(ignorable):
    if hidden and hidden[-1][1] + 1 == c:
        hidden[-1][1] = c
    else:
        hidden.append([c, c])

# ── Letters and marks with one character for both ────────────────────────────────────────────

excluded = set()
for f in lines("DerivedNormalizationProps.txt"):
    if f[1] == "Full_Composition_Exclusion":
        excluded.update(span(f[0]))
pairs = []
for f in lines("UnicodeData.txt"):
    if not f[5] or f[5].startswith("<"):
        continue
    whole, parts = int(f[0], 16), [int(x, 16) for x in f[5].split()]
    if len(parts) == 2 and 0x300 <= parts[1] <= 0x36F and whole not in excluded:
        if whole > 0xFFFF:
            continue  # two letters of Todhri, a script no UI font here has; they don't fit a u16
        assert parts[0] < 0x10000
        assert classes.get(parts[1]) in ("extend", "conjunct_extend"), hex(parts[1])
        # So a letter and its marks never reach past the cluster the letter is in.
        assert classes.get(parts[0], "other") in ("other", "pictograph") and whole not in classes, hex(whole)
        pairs.append((parts[0], parts[1], whole))
pairs.sort()

# ── The file ─────────────────────────────────────────────────────────────────────────────────

out = io.StringIO()
p = lambda *a: print(*a, file=out)
p(f"""//! Tables for unicode.zig, from the Unicode Character Database {VERSION}. Written by
//! testing/unicode.py; don't edit them by hand.
//!
//! Copyright © 1991-2026 Unicode, Inc. Unicode License V3: see THIRD_PARTY.md.

/// What a character does where two could be cut apart: its Grapheme_Cluster_Break,
/// Extended_Pictographic and Indic_Conjunct_Break properties in one. `extend` breaks a conjunct,
/// `conjunct_extend` doesn't, and `linker` makes one; `letter_linker` is a linker that isn't an
/// extender. Whole Hangul syllables aren't here.
pub const Class = enum(u5) {{
    other,
    cr,
    lf,
    control,
    extend,
    conjunct_extend,
    linker,
    letter_linker,
    consonant,
    zwj,
    regional,
    prepend,
    spacing,
    l,
    v,
    t,
    pictograph,
}};

/// The first of a run of characters of one class. The run goes on to the next entry.
pub const Run = packed struct(u32) {{ first: u21, class: Class, _: u6 = 0 }};

/// A letter, a mark, and the one character for both.
pub const Pair = extern struct {{ base: u16, mark: u16, whole: u16 }};

/// Every run, in order.
pub const runs = [_]Run{{""")
for c, name in runs:
    p(f"    .{{ .first = 0x{c:X}, .class = .{name} }},")
p("""};

/// What a character is among emoji: none, one that is shown as text unless a selector or what it is
/// joined with says otherwise, or one that is shown as a picture (Emoji_Presentation).
pub const Emoji = enum(u2) { none, text, picture };

/// The first of a run of characters that are the same among emoji, and whether they take a skin
/// tone (Emoji_Modifier_Base). The run goes on to the next entry.
pub const EmojiRun = packed struct(u32) { first: u21, kind: Emoji, base: bool, _: u8 = 0 };

/// Every run of the characters above ASCII, in order.
pub const emoji_runs = [_]EmojiRun{""")
for c, base, kind in emoji_runs:
    p(f"    .{{ .first = 0x{c:X}, .kind = .{kind}, .base = {str(base).lower()} }},")
p("""};

/// Default_Ignorable_Code_Point: the first and last of each range, in order.
pub const ignorable = [_][2]u21{""")
for a, b in hidden:
    p(f"    .{{ 0x{a:X}, 0x{b:X} }},")
p("""};

/// The canonical compositions with a mark from U+0300 to U+036F and a letter below U+10000, by letter
/// and then by mark.
pub const pairs = [_]Pair{""")
for a, b, c in pairs:
    p(f"    .{{ .base = 0x{a:X}, .mark = 0x{b:X}, .whole = 0x{c:X} }},")
p("};")
print(f"{len(runs)} runs ({len(runs) * 4} bytes), {len(emoji_runs)} emoji runs ({len(emoji_runs) * 4}), {len(hidden)} ignorable ranges ({len(hidden) * 8}), {len(pairs)} pairs ({len(pairs) * 6})", file=sys.stderr)

if check:
    stale = []
    with open(os.path.join(HERE, "..", "unicode_tables.zig"), encoding="utf-8") as f:
        if f.read() != out.getvalue():
            stale.append("unicode_tables.zig")
    with open(os.path.join(HERE, "GraphemeBreakTest.txt"), "rb") as ours, open(os.path.join(UCD, "auxiliary/GraphemeBreakTest.txt"), "rb") as theirs:
        if ours.read() != theirs.read():
            stale.append("testing/GraphemeBreakTest.txt")
    if stale:
        raise SystemExit("not what Unicode " + VERSION + " gives: " + ", ".join(stale))
    print("up to date", file=sys.stderr)
else:
    sys.stdout.write(out.getvalue())
